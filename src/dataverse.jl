# functionality to query dataverse deposits
# - get all JPE papers on datavers
# - with associated status (published, draft, revision) )

dvserver() = "https://dataverse.harvard.edu"

"demo.dataverse.org sandbox instance — used to test write operations (e.g. file replace) without touching production data; pair with dvdemotoken()"
dvdemoserver() = "https://demo.dataverse.org"


"""
Get all metadata associated to a dataverse dataset

example
```julia
dv_get_dataset_metadata("doi:10.7910/DVN/VXR3XB")
```
"""
function dv_get_dataset_metadata(doi::String)
    url = "$(dvserver())/api/datasets/:persistentId/versions/:latest?persistentId=$(doi)"
    headers = Dict("X-Dataverse-key" => dvtoken())
    response = HTTP.get(url, headers)
    result = JSON.parse(String(response.body); dicttype=Dict)
    
    if result["status"] == "OK"
        return result["data"]
    else
        error("API error: $(result["message"])")
    end
end


"""
    dv_file_checksum(datafile::Dict) -> (type, value)

Read a `dataFile`'s checksum, whatever algorithm the instance uses.

Dataverse only emits the flat `dataFile["md5"]` field when the installation's
hash algorithm is MD5; otherwise the digest lives in
`dataFile["checksum"] = {"type" => ..., "value" => ...}` and there is no MD5
anywhere in the response. demo.dataverse.org now returns SHA-256, which is
what made every `dataFile["md5"]` lookup here throw `KeyError("md5")`.

Returns the algorithm name as Dataverse spells it (`"MD5"`, `"SHA-1"`,
`"SHA-256"`, `"SHA-512"`) alongside the hex digest, so callers can hash
local files the same way -- see [`local_checksum`](@ref).
"""
function dv_file_checksum(datafile::AbstractDict)
    haskey(datafile, "md5") && return ("MD5", datafile["md5"])
    c = get(datafile, "checksum", nothing)
    isnothing(c) &&
        error("dataFile $(get(datafile, "id", "?")) has neither an \"md5\" field nor a \"checksum\" object")
    return (c["type"], c["value"])
end

"""
    local_checksum(path::String, algorithm::String) -> String

Hex digest of `path` under the algorithm Dataverse reported for the dataset
(see [`dv_file_checksum`](@ref)), so local and remote digests are comparable.
Errors on an algorithm we can't compute rather than returning a digest that
would silently never match.
"""
function local_checksum(path::String, algorithm::String)
    bytes = read(path)
    algorithm == "MD5"     && return bytes2hex(md5(bytes))
    algorithm == "SHA-1"   && return bytes2hex(sha1(bytes))
    algorithm == "SHA-256" && return bytes2hex(sha256(bytes))
    algorithm == "SHA-512" && return bytes2hex(sha512(bytes))
    error("unsupported Dataverse checksum algorithm \"$algorithm\" -- cannot verify $path")
end

"""
    dv_checksum_algorithm(dv_files) -> String

The single algorithm used across a dataset's files. All files on an
installation share its hash algorithm, so a mix means something is wrong and
is worth erroring on rather than silently comparing digests of different
kinds (which would classify every file as a mismatch).
"""
function dv_checksum_algorithm(dv_files)
    algos = unique(f.checksum_type for f in dv_files)
    length(algos) == 1 ||
        error("dataset mixes checksum algorithms $(algos) -- cannot verify against local files")
    return algos[1]
end

function dv_get_file_list(meta::Dict)
    return [begin
        algo, digest = dv_file_checksum(f["dataFile"])
        (
            filename = f["dataFile"]["filename"],
            filesize = f["dataFile"]["filesize"],
            md5      = digest,
            checksum_type = algo,
        )
    end for f in meta["files"]]
end

function dv_get_publication_citation(meta::Dict)
    fields = meta["metadataBlocks"]["citation"]["fields"]
    pub_field = findfirst(f -> f["typeName"] == "publication", fields)
    isnothing(pub_field) && error("No publication field found")
    return fields[pub_field]["value"][1]["publicationCitation"]["value"]
end

"""
    _hash_tree(base::String; exclude_prefixes = String[])

Walk `base`, hashing every file except `__MACOSX`/dotdirs, `.zip` files
sitting directly in `base`, and anything under `exclude_prefixes` (absolute
paths). Shared by both branches of [`local_file_md5s`](@ref) — hashing an
in-place package and hashing a `zip_extract_to_scratch` scratch dir are the
same walk, just rooted differently.

`algorithm` must match what the Dataverse instance reports for the dataset
being compared against (see [`dv_file_checksum`](@ref)); hashing with a
different one yields digests that never match, which would read as "every
file differs" rather than as an error.
"""
function _hash_tree(base::String; exclude_prefixes::Vector{String} = String[],
                    algorithm::String = "MD5")
    result = Dict{String, @NamedTuple{path::String, basename::String}}()
    for (dirpath, _, files) in walkdir(base)
        if contains(dirpath, "__MACOSX") || any(startswith(p, ".") for p in splitpath(dirpath))
            continue
        end
        if any(p -> dirpath == p || startswith(dirpath, p * "/"), exclude_prefixes)
            continue
        end

        for file in files
            if dirpath == base && endswith(file, ".zip")
                continue
            end
            fullpath = joinpath(dirpath, file)
            relpath_ = relpath(fullpath, base)
            hash = local_checksum(fullpath, algorithm)
            result[hash] = (path = relpath_, basename = file)
        end
    end
    result
end

"""
    local_file_md5s(root::String; exclude = String[])

`exclude` is a list of paths relative to the archive root (e.g.
`["PackageName/confidential-data-do-not-publish"]`) that are never hashed.

When `root` contains exactly one `.zip`, it's extracted to a local scratch
directory via [`zip_extract_to_scratch`](@ref) (which deletes `exclude`d
folders immediately after extracting) — hashed alongside any loose files
sitting next to the zip in `root` itself. Otherwise (0 or >1 zips — already
unzipped, or a left-over from a prior run) `root` is hashed in place, with
`exclude` applied directly against what's already on disk.
"""
function local_file_md5s(root::String; exclude::Vector{String} = String[],
                         algorithm::String = "MD5")
    zips = filter(f -> isfile(f) && endswith(lowercase(f), ".zip"), readdir(root, join = true))

    if length(zips) == 1
        scratch = zip_extract_to_scratch(zips[1]; exclude = exclude)
        try
            merge(_hash_tree(root; algorithm = algorithm),
                  _hash_tree(scratch; algorithm = algorithm))
        finally
            rm_retry(scratch)
        end
    else
        length(zips) == 0 || @warn "local_file_md5s: expected exactly one zip in $root, found $(length(zips)) — hashing what's already on disk without extracting any of them."
        _hash_tree(root; exclude_prefixes = [joinpath(root, e) for e in exclude],
                   algorithm = algorithm)
    end
end

function dv_check_replication_package(meta::Dict, local_root::String; exclude::Vector{String} = String[])
    dv_files  = dv_get_file_list(meta)
    # Hash locally with whatever algorithm the instance used, or every digest
    # mismatches and the report reads as "no file matches" instead of erroring.
    algorithm = dv_checksum_algorithm(dv_files)
    local_md5s = local_file_md5s(local_root; exclude = exclude, algorithm = algorithm)
    dv_md5s = Dict(f.md5 => f.filename for f in dv_files)

    matched       = [(dv_name = dv_md5s[md5], local_path = info.path) 
                     for (md5, info) in local_md5s 
                     if haskey(dv_md5s, md5) && dv_md5s[md5] == info.basename]
    
    hash_match_name_mismatch = [(dv_name = dv_md5s[md5], local_path = info.path, local_name = info.basename)
                                for (md5, info) in local_md5s
                                if haskey(dv_md5s, md5) && dv_md5s[md5] != info.basename]
    
    only_local    = [info.path for (md5, info) in local_md5s if !haskey(dv_md5s, md5)]
    only_dv       = [name for (md5, name) in dv_md5s if !haskey(local_md5s, md5)]

    return (matched = matched, 
            hash_match_name_mismatch = hash_match_name_mismatch,
            only_local = only_local, 
            only_dv = only_dv)
end

function dv_check_report(nt::NamedTuple; exclude::Vector{String} = String[])

    answer = 0

    while answer < 6
        exclude_note = isempty(exclude) ? "" : """

        ⚠ PARTIAL CHECK — excluded from local hashing: $(join(exclude, ", "))
        If any of these were deposited on Dataverse anyway, they will show up
        below as "only on dv", not as a match — treat that bucket as the
        safety net for this run, not as noise.
        """
        @info """
        File checks on dataverse report:$(exclude_note)
        1. md5 and names matched: $(length(nt.matched))
        2. md5 matches, not name: $(length(nt.hash_match_name_mismatch))
        3. files existing only locally: $(length(nt.only_local))
        4. files existing only on dv: $(length(nt.only_dv))
        """
        println("want to see?")
        yes_no_menu = RadioMenu(["no (n)","1. md5 and names matched (m)","2. md5 matches, not name (r)","3. files existing only locally (l)","4. files existing only on dv (d)","exit (e)"],keybindings = ['n','m','r','l','d','e'])  # Default is first option 
        answer = request(yes_no_menu)
        if answer == 1
            # nothing
        elseif answer == 2
            pretty_table(select(DataFrame(nt.matched), :dv_name, :local_path), header = [:dv_name, :local_path])
        elseif answer == 3
            pretty_table(select(DataFrame(nt.hash_match_name_mismatch), :dv_name, :local_name), header = [:dv_name, :local_name])
        elseif answer == 4
            run(pipeline(IOBuffer(join(nt.only_local, "\n")), `cat`, `less`))
        elseif answer == 5
            run(pipeline(IOBuffer(join(nt.only_dv, "\n")), `cat`, `less`))
        end
    end
end

"""
    resolve_exclusion(entries, dir::String)

Interactive drill-down for a single flagged folder: exclude `dir` whole,
include it whole (exclude nothing), or descend into its immediate children
(via [`immediate_children_sizes`](@ref), ignoring `threshold_gb`) and let the
user pick which of those to exclude instead — recursing again on any child
the user chooses, so a large folder with real substructure can be pared down
to just the parts that actually need excluding rather than all-or-nothing.

# Returns
- `Vector{String}`: paths (relative to the package root) to exclude. Can be
  empty if the user drills in and selects nothing.
"""
function resolve_exclusion(entries, dir::String)
    children = immediate_children_sizes(entries, dir)
    isempty(children) && return [dir]

    println("\n$dir breaks down into:")
    for c in children
        println("  $(format_size_gb(c.size_gb))   $(c.path)")
    end

    menu = RadioMenu([
        "Exclude entire folder: $dir",
        "Select specific contents of $dir to exclude",
        "Include everything in $dir (exclude nothing)",
    ])
    choice = request(menu)
    choice == 1 && return [dir]
    choice == 3 && return String[]

    select_menu = MultiSelectMenu(["$(format_size_gb(c.size_gb))   $(c.path)" for c in children])
    chosen = request(select_menu)
    isempty(chosen) && return String[]

    result = String[]
    for i in chosen
        append!(result, resolve_exclusion(entries, children[i].path))
    end
    result
end

"""
    dv_prompt_large_folder_exclusions(package_path; max_pkg_size_gb = 5.0, threshold_gb = 1.0)

Guard against unzipping a package too large for local disk. If `package_path`
exceeds `max_pkg_size_gb`, lists folders at or above `threshold_gb` (from the
zip listing if a zip is present, else from what's already on disk) and lets
the user choose what to do before any extraction/hashing happens.

Choosing "Exclude flagged folder(s)" always opens a `MultiSelectMenu` over the
flagged folders (pre-checked) — even when only one was flagged — so the user
explicitly confirms rather than having it silently auto-excluded. For each
folder selected there, the user can also choose to drill in
([`resolve_exclusion`](@ref)) instead of excluding it wholesale, to exclude
only part of it.

# Returns
- `Vector{String}`: paths (relative to `package_path`) to exclude from
  extraction and hashing. Empty means "proceed with everything". `nothing`
  means the user aborted.
"""
function dv_prompt_large_folder_exclusions(package_path::String; max_pkg_size_gb::Real = 5.0, threshold_gb::Real = 1.0)
    # Measure UNCOMPRESSED size when a zip is present — disk_size_gb on the zip
    # itself only sees the compressed footprint, which can look small while the
    # extracted content is many times larger (the exact way a 5GB threshold can
    # silently pass through a package that fills the disk on extraction).
    zips = filter(f -> isfile(f) && endswith(lowercase(f), ".zip"), readdir(package_path, join = true))
    entries = length(zips) == 1 ? zip_entry_sizes(zips[1]) : disk_entry_sizes(package_path)

    size_gb = sum(e.size for e in entries) / 1024^3
    size_gb <= max_pkg_size_gb && return String[]

    @info "Package at $package_path is $(round(size_gb, digits=2)) GB uncompressed (exceeds max_pkg_size_gb = $max_pkg_size_gb)."

    while true
        flagged = aggregate_dir_sizes(entries; threshold_gb = threshold_gb)

        if isempty(flagged)
            @info "No individual folder exceeds $threshold_gb GB — nothing to flag."
            return String[]
        end

        println("\nLarge folders found (>= $threshold_gb GB):")
        for f in flagged
            println("  $(format_size_gb(f.size_gb))   $(f.path)")
        end

        menu = RadioMenu(["Unzip everything", "Exclude flagged folder(s)", "Browse full listing first", "Abort"])
        choice = request(menu)

        if choice == 1
            return String[]
        elseif choice == 2
            options = ["$(format_size_gb(f.size_gb))   $(f.path)" for f in flagged]
            select_menu = MultiSelectMenu(options; selected = Set(1:length(flagged)))
            chosen_idxs = request(select_menu)
            if isempty(chosen_idxs)
                println("\nNothing selected for exclusion — back to menu.")
                continue
            end
            exclude = String[]
            for i in sort(collect(chosen_idxs))
                f = flagged[i]
                drill_menu = RadioMenu([
                    "Exclude entire folder: $(f.path) ($(format_size_gb(f.size_gb)))",
                    "Drill in to choose specific contents of $(f.path)",
                ])
                if request(drill_menu) == 1
                    push!(exclude, f.path)
                else
                    append!(exclude, resolve_exclusion(entries, f.path))
                end
            end
            return exclude
        elseif choice == 3
            browse_package_contents(package_path)
            # loop back to the menu
        else
            @info "Aborted by user — no files extracted or hashed."
            return nothing
        end
    end
end

function dv_get_file_report(paperID; max_pkg_size_gb::Real = 5.0, folder_threshold_gb::Real = 1.0)
    # get location of local repo
    paper = db_filter_paper(paperID)
    if nrow(paper) != 1
        error("Paper ID $paperID not found or has multiple entries")
    end

    doi = get_package_doi(paperID)
    # get file list and md5 hashes from dv
    dv_meta = dv_get_dataset_metadata(doi)

    r = NamedTuple(paper[1, :])
    localloc = get_dbox_loc(r.journal, r.paper_slug, r.round, full = true)
    package_path = joinpath(localloc, "replication-package")

    exclude = dv_prompt_large_folder_exclusions(package_path; max_pkg_size_gb = max_pkg_size_gb, threshold_gb = folder_threshold_gb)
    isnothing(exclude) && return nothing

    file_checks = dv_check_replication_package(dv_meta, package_path; exclude = exclude)

    dv_check_report(file_checks; exclude = exclude)
end


function dv_fetch_all_datasets(; subtree::String="JPE", include_size = true)

    base_url = "$(dvserver())/api/search"
    query_params = "q=*&subtree=$(subtree)&showEntityIds=true&showDrafts=true&type=dataset&per_page=100"
    headers = ["X-Dataverse-key" => dvtoken()]

    start = 0
    all_items = []
    all_meta = []

    while true
        url = "$base_url?$query_params&start=$start"

        response = HTTP.get(url, headers)
        if response.status != 200
            error("Failed at start=$start: HTTP $(response.status)")
        end

        data = JSON.parse(String(response.body); dicttype=Dict)
        items = data["data"]["items"]

        if isempty(items)
            break
        end

        if include_size
            for item in items
                doi = item["global_id"]
                size_mb = dv_get_dataset_total_size(doi)
                item["size_mb"] = size_mb
            end
        end

        append!(all_items, items)
        start += length(items)
    end

    return all_items
end

function dv_get_dataset_total_size(persistent_id::String)
    url = "$(dvserver())/api/datasets/:persistentId?persistentId=$(persistent_id)"
    headers = Dict("X-Dataverse-key" => dvtoken())

    try
        response = HTTP.get(url, headers)
        if response.status != 200
            @warn "Failed to get metadata for $persistent_id: HTTP $(response.status)"
            return missing
        end

        metadata = JSON.parse(String(response.body); dicttype=Dict)
        files = get(metadata["data"]["latestVersion"], "files", [])
        if isempty(files)
            return 0.0
        else
            total_bytes = sum(get(file["dataFile"], "filesize", 0) for file in files)
            return total_bytes / 1024^2  # MB
        end
    catch e
        @warn "Error fetching size for $persistent_id: $e"
        return missing
    end
end

function dv_is_draft(meta::Dict)
    return meta["versionState"] == "DRAFT"
end


function dv_filter_published_datasets(datasets::Vector{Any})
    published_items = filter(
        dataset -> begin
            status_list = dataset["publicationStatuses"]
            "Published" in status_list
        end, 
        datasets)

    return published_items
end

function dv_get_all_drafts()
    # Fetch all datasets
    all_datasets = dv_fetch_all_datasets()

    # Filter for Draft and In Review datasets
    draft_review_datasets = dv_filter_draft_review_datasets(all_datasets)

    if isempty(draft_review_datasets)
        println("no drafts found")
    else

        # get list of authorname and doi
        names = [split(split(first(i[:authors]),",")[1]," ")[1] for i in draft_review_datasets]
        dois = [i[:global_id] for i in draft_review_datasets]
        
        d = DataFrame(name = names,doi = dois)
        CSV.write(joinpath(@__DIR__,"..","drafts.csv"),d)
        d

    end
    
end

function dv_get_all_published()
    # Fetch all datasets
    all_datasets = dv_fetch_all_datasets()

    # Filter for Draft and In Review datasets
    published_datasets = dv_filter_published_datasets(all_datasets)

    # get list of authorname and doi
    names = [split(split(first(i[:authors]),",")[1]," ")[1] for i in published_datasets]
    dois = [i[:global_id] for i in published_datasets]
    sizes = [i[:size_mb] for i in published_datasets]
    
    d = DataFrame(name = names,doi = dois,sizeMB = sizes)
    sort!(d,:sizeMB,rev = true)
    CSV.write(joinpath(@__DIR__,"..","published.csv"),d)
    d

    
    
end

function dv_filter_recent_datasets(datasets::Vector{Any}; days_ago::Int=90)
    cutoff_date = Dates.today() - Day(days_ago)

    recent_items = []
    
    for dataset in datasets
        date_str = get(dataset, "updatedAt", nothing)
        if date_str === nothing
            println("Missing 'updatedAt' field for dataset: ", dataset["name"])  # Debugging line
            continue
        end

        # Remove 'Z' if present (Zulu time/UTC)
        date_str = replace(date_str, "Z" => "")

        # Try parsing the timestamp
        date_obj = tryparse(DateTime, date_str, dateformat"yyyy-mm-ddTHH:MM:SS")

        if date_obj === nothing
            println("Failed to parse 'updatedAt' for dataset: ", dataset["name"], " (", date_str, ")")  # Debugging line
            continue
        end

        # Compare the parsed date to the cutoff
        if Date(date_obj) >= cutoff_date
            push!(recent_items, dataset)
        end
    end

    return recent_items
end


function dv_get_dataset_by_doi(doi::String, token::String)
    # Dataverse API URL for retrieving a dataset by its DOI
    url = "$(dvserver())/api/datasets/:persistentId?persistentId=$(doi)"

    # Set the access token in the headers
    headers = Dict("X-Dataverse-key" => token)

    # Send the GET request to fetch the dataset
    response = HTTP.get(url, headers)

    # Parse the JSON response
    dataset = JSON.parse(String(response.body); dicttype=Dict)

    # Return the dataset (or nothing if not found)
    return dataset["data"]  # Dataset details
end

dv_doi_from_url(url) = replace(url, "https://doi.org/" => "doi:")

"get an entire dataset from dv"
function dv_download_dataset(doi_or_url::String)

    persistent_id = dv_doi_from_url(doi_or_url)
    println(persistent_id)

    haskey(ENV,"JPE_DV") || error("You must set ENV var JPE_DV")

    dest = joinpath((root()), "replication-package" )

    # Construct the request URL
    url = "$(dvserver())/api/access/dataset/:persistentId/?persistentId=$(persistent_id)"
    
    # Set the request headers with the Dataverse API key
    headers = Dict("X-Dataverse-key" => ENV["JPE_DV"])
    
    # Send the GET request to the API
    # d = download(url, headers = headers, output = )
    response = HTTP.get(url, headers)
    
    # Handle the response (assuming the dataset is available for download)
    if response.status == 200
        @info "Dataset downloaded successfully."
        # Optionally, save the content to a file
        filename = "dataset_download.zip"  # Adjust this based on the file type you're downloading
        open(filename, "w") do f
            write(f, response.body)
        end
        @info "Dataset saved to: $filename"
        # Now unzip the file if it is a .zip file
        run(`unzip $filename -d $dest`)
        rm(filename)

    else
        @warn "Failed to fetch dataset. Status code: ", response.status
    end
end





# for large datasets, need to download each file one by one.

function dv_get_versions(doi)
    url = "$(dvserver())/api/datasets/:persistentId/versions?persistentId=$(doi)"
    headers = Dict("X-Dataverse-key" => dvtoken())
    response = HTTP.get(url, headers)
    result = JSON.parse(String(response.body); dicttype=Dict)
    
    if result["status"] == "OK"
        return result["data"]
    else
        error("API error: $(result["message"])")
    end

end

"get list of all files in a dataset"
function dv_get_dataset_files(persistent_id::String; base_url::String = dvserver(), api_token::String = dvtoken())
    url = "$(base_url)/api/datasets/:persistentId/versions/:latest/files?persistentId=$(persistent_id)"
    headers = Dict("X-Dataverse-key" => api_token)
    response = HTTP.get(url, headers)
    result = JSON.parse(String(response.body); dicttype=Dict)

    if result["status"] == "OK"
        return result["data"]
    else
        error("API error: $(result["message"])")
    end
end

function dv_download_file(file_id::Int, file_name::String)
    url = "$(dvserver())/api/access/datafile/$(file_id)"
    headers = Dict("X-Dataverse-key" => dvtoken())
    
    # Send the GET request to download the file
    response = HTTP.get(url, headers)

    if response.status == 200
        open(file_name, "w") do f
            write(f, response.body)
        end
        println("Downloaded file: ", file_name)
    else
        println("Failed to download file with ID $(file_id). Status code: ", response.status)
    end
end

# Main function to download all files in a dataset
function download_dataset_files(api_token::String, server_url::String, persistent_id::String)
    files = dv_get_dataset_files(persistent_id)
    
    for file in files
        file_id = file["dataFile"]["id"]
        file_name = file["dataFile"]["filename"]
        dv_download_file(file_id, file_name)
    end
end

# ─────────────────────────────────────────────────────────────────────────
# Downloads/citations report: matches JPE replication packages on Dataverse
# to their journal article (via Crossref) to compare package downloads
# against article citations, x-axis = time since article publication.
# ─────────────────────────────────────────────────────────────────────────

"""
    _dv_makedatacount_metric(package_doi, metric; retries = 4)

Fetch a single Make Data Count metric (`"downloadsTotal"` or `"viewsTotal"`)
for a dataverse dataset. Harvard Dataverse's load balancer throttles rapid
back-to-back requests with a bare 403 (no Retry-After header), so this
retries with exponential backoff.
"""
function _dv_makedatacount_metric(package_doi::AbstractString, metric::AbstractString; retries::Int = 4)
    url = "$(dvserver())/api/datasets/:persistentId/makeDataCount/$(metric)?persistentId=$(package_doi)"
    headers = Dict("X-Dataverse-key" => dvtoken())
    for attempt in 1:retries
        try
            response = HTTP.get(url, headers)
            result = JSON.parse(String(response.body); dicttype=Dict)
            return result["data"][metric]
        catch e
            attempt == retries && rethrow(e)
            sleep(2.0 * attempt)
        end
    end
end

"cumulative download count for a dataverse dataset (Make Data Count)"
dv_downloads_total(package_doi::AbstractString; retries::Int = 4) =
    _dv_makedatacount_metric(package_doi, "downloadsTotal"; retries)

"cumulative view count for a dataverse dataset (Make Data Count)"
dv_views_total(package_doi::AbstractString; retries::Int = 4) =
    _dv_makedatacount_metric(package_doi, "viewsTotal"; retries)

"unique-user download count for a dataverse dataset (Make Data Count; COUNTER double-click-filtered)"
dv_downloads_unique(package_doi::AbstractString; retries::Int = 4) =
    _dv_makedatacount_metric(package_doi, "downloadsUnique"; retries)

"unique-user view count for a dataverse dataset (Make Data Count; COUNTER double-click-filtered)"
dv_views_unique(package_doi::AbstractString; retries::Int = 4) =
    _dv_makedatacount_metric(package_doi, "viewsUnique"; retries)

"citation count for a journal article DOI, via OpenAlex"
function openalex_citations(article_doi::AbstractString)
    url = "https://api.openalex.org/works/https://doi.org/$(article_doi)?mailto=jpe.dataeditor@gmail.com"
    response = HTTP.get(url)
    result = JSON.parse(String(response.body); dicttype=Dict)
    result["cited_by_count"]
end

"""
    crossref_pub_date(doi)

Single-DOI Crossref lookup for a reliable publication date. Only used as a
fallback when the DOI isn't already in the bulk-fetched `dv_jpe_journal_articles`
table — OpenAlex's own `publication_date` field has been observed to be wrong
(e.g. reporting 2009 for an article Crossref correctly dates to 2023-12-01),
so Crossref is the trusted source for dates here, not OpenAlex.
"""
function crossref_pub_date(doi::AbstractString)
    url = "https://api.crossref.org/works/$(doi)"
    response = HTTP.get(url)
    result = JSON.parse(String(response.body); dicttype=Dict)
    parts = get(get(result["message"], "published", Dict()), "date-parts", [[nothing]])[1]
    isnothing(parts[1]) && return missing
    y = parts[1]
    m = length(parts) >= 2 ? parts[2] : 1
    d = length(parts) >= 3 ? parts[3] : 1
    Date(y, m, d)
end

"regex-extract a journal article DOI from a dataverse dataset's own `publications` metadata, if present"
function dv_extract_article_doi(item::Dict)
    pubs = get(item, "publications", nothing)
    (isnothing(pubs) || isempty(pubs)) && return missing
    citation = get(pubs[1], "citation", "")
    m = match(r"doi\.org/(10\.\d{4,}[^\s\"]+)", citation)
    isnothing(m) ? missing : rstrip(m.captures[1], ['.', ')', ']', '"'])
end

"""
    dv_jpe_journal_articles(; since = Date(2020,1,1))

Pull the full JPE journal table of contents from Crossref (ISSN 0022-3808),
filtered to real articles (drops Front Matter / Recent Referees noise, which
carry no author list).
"""
function dv_jpe_journal_articles(; since::Date = Date(2020, 1, 1))
    issn = "0022-3808"
    url = "https://api.crossref.org/journals/$(issn)/works?filter=from-pub-date:$(since),type:journal-article&rows=1000&select=DOI,title,published,author"
    response = HTTP.get(url)
    result = JSON.parse(String(response.body); dicttype=Dict)
    items = result["message"]["items"]

    rows = NamedTuple[]
    for it in items
        authors = get(it, "author", [])
        isempty(authors) && continue
        title = get(it, "title", [""])
        isempty(title) && continue
        parts = get(get(it, "published", Dict()), "date-parts", [[nothing]])[1]
        isnothing(parts[1]) && continue
        y = parts[1]
        m = length(parts) >= 2 ? parts[2] : 1
        d = length(parts) >= 3 ? parts[3] : 1
        push!(rows, (
            doi = it["DOI"],
            title = title[1],
            pub_date = Date(y, m, d),
            authors = [lowercase(get(a, "family", "")) for a in authors]
        ))
    end
    DataFrame(rows)
end

"extract surname from an author name, handling both \"Last, First\" and \"First Last\" formats"
function _surname(a::AbstractString)
    a = strip(a)
    parts = split(a, ",")
    surname = length(parts) > 1 ? parts[1] : split(a)[end]
    lowercase(strip(surname))
end

"normalize a title for fuzzy matching: lowercase, strip accents/punctuation, token set"
function _title_tokens(s::AbstractString)
    s = Unicode.normalize(lowercase(s), stripmark = true)
    s = replace(s, r"[^a-z0-9\s]" => " ")
    Set(split(s))
end

"""
    dv_match_article(item::Dict, articles::DataFrame)

Identify which journal article a dataverse dataset belongs to: try the
dataset's own linked-publication field first, then fall back to fuzzy
title/author matching against the Crossref JPE table of contents (needed
because at posting time `item["publications"]` is usually still empty — the
paper is only "forthcoming").
"""
function dv_match_article(item::Dict, articles::DataFrame)
    direct = dv_extract_article_doi(item)
    !ismissing(direct) && return direct

    dataset_title = replace(item["name"], r"^Replication (Data|Code|Codes)( and Instructions)? for:?\s*"i => "")
    dataset_title = strip(dataset_title, ['"', '“', '”', ' '])
    dtoks = _title_tokens(dataset_title)
    isempty(dtoks) && return missing

    dataset_surnames = Set(_surname(a) for a in get(item, "authors", []))

    best_doi, best_score = missing, 0.0
    for r in eachrow(articles)
        isempty(intersect(dataset_surnames, Set(r.authors))) && continue
        atoks = _title_tokens(r.title)
        isempty(atoks) && continue
        score = length(intersect(dtoks, atoks)) / min(length(dtoks), length(atoks))
        if score > best_score
            best_score, best_doi = score, r.doi
        end
    end

    best_score >= 0.6 ? best_doi : missing
end

"""
    dv_metrics_report(; write_csv = true, out_dir = joinpath(homedir(), "git", "jpe", "Reports", "data"))

Build the downloads-vs-citations dataset for the bi-annual report: every
published JPE dataverse package, matched to its journal article (Crossref),
with cumulative downloads (Dataverse Make Data Count) and citations
(OpenAlex), plus the article's publication date to anchor "time since
publication" on the x-axis.
"""
function dv_metrics_report(; write_csv = true, out_dir = joinpath(homedir(), "git", "jpe", "Reports", "data"))
    @info "fetching all JPE datasets from dataverse..."
    all_datasets = dv_fetch_all_datasets(subtree = "JPE", include_size = false)
    published = dv_filter_published_datasets(all_datasets)
    @info "$(length(published)) published datasets found"

    @info "fetching JPE journal table of contents from Crossref..."
    articles = dv_jpe_journal_articles()
    @info "$(nrow(articles)) journal articles found"
    pub_dates = Dict(String(r.doi) => r.pub_date for r in eachrow(articles))

    rows = NamedTuple[]
    n_unmatched = 0
    for item in published
        package_doi = item["global_id"]
        article_doi = dv_match_article(item, articles)
        if ismissing(article_doi)
            n_unmatched += 1
            continue
        end
        article_doi = String(article_doi)

        downloads = try
            dv_downloads_total(package_doi)
        catch e
            @warn "downloads fetch failed for $package_doi" exception=e
            missing
        end
        sleep(0.3)

        citations = try
            openalex_citations(article_doi)
        catch e
            @warn "OpenAlex fetch failed for $article_doi" exception=e
            missing
        end

        pub_date = get(pub_dates, article_doi) do
            try
                crossref_pub_date(article_doi)
            catch e
                @warn "Crossref pub date fetch failed for $article_doi" exception=e
                missing
            end
        end

        push!(rows, (
            package_doi = package_doi,
            article_doi = article_doi,
            downloads = downloads,
            citations = citations,
            article_pub_date = pub_date
        ))
    end

    df = DataFrame(rows)
    @info "$(nrow(df)) datasets matched to an article, $n_unmatched unmatched"

    if write_csv
        mkpath(out_dir)
        path = joinpath(out_dir, "dataverse_metrics_$(Dates.format(today(), "yyyy-mm-dd")).csv")
        CSV.write(path, df)
        @info "wrote $path"
    end

    df
end

"""
    _dv_retry_ratio(total, unique)

`total / unique`, i.e. how many counted events per distinct user — a rough
proxy for how much retry friction (e.g. Dataverse's download page getting
stuck and users retrying) inflates the `Total` metric relative to genuine
unique engagement. `missing` if either input is `missing` or `unique == 0`.
"""
_dv_retry_ratio(total, unique) =
    (ismissing(total) || ismissing(unique) || unique == 0) ? missing : total / unique

"""
    dv_published_metrics_report(; save_csv = false, out_dir = joinpath(homedir(), "git", "jpe", "Reports", "data"))

Views and downloads (Make Data Count) for every published replication package
tracked in the JPE database — i.e. every `papers` row with
`status == "published_package"` and a non-missing `doi`. Unlike
[`dv_metrics_report`](@ref) (which crawls the whole Dataverse subtree and
fuzzy-matches datasets to journal articles), this is sourced directly from
the database's own `doi` field, so it needs no Crossref matching.

Reports both the `Total` (all counted events) and `Unique` (distinct users,
COUNTER double-click-filtered) variants of each metric — `Total` and
`Unique` are already both bot-filtered per the COUNTER Code of Practice that
Dataverse's Make Data Count implementation follows, so `Unique` isn't a
"debottified" version of `Total`; it's a distinct-user count vs. an
all-events count. Also reports `views_retry_ratio`/`downloads_retry_ratio`
(`Total / Unique`) as a rough proxy for retry friction — e.g. Dataverse's
download page getting stuck and users repeatedly retrying inflates `Total`
without adding real readers.
"""
function dv_published_metrics_report(; save_csv::Bool = false, out_dir::String = joinpath(homedir(), "git", "jpe", "Reports", "data"))
    published = @chain db_df("papers") begin
        subset(:status => ByRow(==("published_package")), :doi => ByRow(!ismissing))
        select(:paper_id, :paper_slug, :doi, :date_published)
    end
    @info "$(nrow(published)) published packages with a doi found"

    views = Vector{Union{Int, Missing}}(missing, nrow(published))
    views_unique = Vector{Union{Int, Missing}}(missing, nrow(published))
    downloads = Vector{Union{Int, Missing}}(missing, nrow(published))
    downloads_unique = Vector{Union{Int, Missing}}(missing, nrow(published))
    for (i, r) in enumerate(eachrow(published))
        try
            views[i] = dv_views_total(r.doi)
        catch e
            @warn "views fetch failed for $(r.doi)" exception = e
        end
        sleep(0.3)
        try
            views_unique[i] = dv_views_unique(r.doi)
        catch e
            @warn "unique views fetch failed for $(r.doi)" exception = e
        end
        sleep(0.3)
        try
            downloads[i] = dv_downloads_total(r.doi)
        catch e
            @warn "downloads fetch failed for $(r.doi)" exception = e
        end
        sleep(0.3)
        try
            downloads_unique[i] = dv_downloads_unique(r.doi)
        catch e
            @warn "unique downloads fetch failed for $(r.doi)" exception = e
        end
        sleep(0.3)
    end
    published.views = views
    published.views_unique = views_unique
    published.downloads = downloads
    published.downloads_unique = downloads_unique
    published.views_retry_ratio = round.(_dv_retry_ratio.(views, views_unique), digits = 1)
    published.downloads_retry_ratio = round.(_dv_retry_ratio.(downloads, downloads_unique), digits = 1)

    pretty_table(published, header = names(published))

    if save_csv
        mkpath(out_dir)
        path = joinpath(out_dir, "dataverse_published_metrics_$(Dates.format(today(), "yyyy-mm-dd")).csv")
        CSV.write(path, published)
        @info "wrote $path"
    end

    published
end

# ─────────────────────────────────────────────────────────────────────────
# Replacing files on an existing (possibly published) deposit — moves the
# dataset back to draft, same as the "Replace" button in the Dataverse UI.
# Verified empirically against demo.dataverse.org: the replace endpoint does
# NOT carry over directoryLabel/description/categories from the file being
# replaced — they silently reset to root/blank unless explicitly re-sent in
# jsonData. This module therefore always reads them from the current file
# and re-sends them.
# ─────────────────────────────────────────────────────────────────────────

"""
    _dv_resolve_replacements(doi, replacements; base_url, api_token)

Match each `old_name => new_local_path` pair in `replacements` against the
dataset's current file list. `old_name` may be a bare filename (must be
unique in the dataset) or `"directoryLabel/filename"` to disambiguate.

Returns a `DataFrame` with one row per requested replacement — `file_id`,
`directory_label`, `description`, `categories`, `dv_md5`, `local_md5`,
`local_size` are `missing` and `status` explains why whenever a row fails
to resolve. Nothing is written to Dataverse at this stage.
"""
function _dv_resolve_replacements(doi::AbstractString, replacements::AbstractDict{<:AbstractString, <:AbstractString};
                                   base_url::String = dvserver(), api_token::String = dvtoken())
    files = dv_get_dataset_files(doi; base_url, api_token)

    by_full = Dict{String, Any}()
    by_base = Dict{String, Vector{Any}}()
    for f in files
        dirlabel = get(f, "directoryLabel", "")
        fname = f["dataFile"]["filename"]
        full = isempty(dirlabel) ? fname : "$(dirlabel)/$(fname)"
        by_full[full] = f
        push!(get!(by_base, fname, Any[]), f)
    end

    rows = NamedTuple[]
    for (old_name, new_path) in replacements
        f = nothing
        status = "ok"
        if haskey(by_full, old_name)
            f = by_full[old_name]
        elseif haskey(by_base, old_name)
            matches = by_base[old_name]
            if length(matches) == 1
                f = matches[1]
            else
                dirs = join([get(m, "directoryLabel", "") for m in matches], ", ")
                status = "ambiguous — matches $(length(matches)) files in: $dirs — qualify as \"directoryLabel/filename\""
            end
        else
            status = "not found in dataset"
        end

        if status == "ok" && !isfile(new_path)
            status = "local file not found: $new_path"
        elseif status == "ok" && filesize(new_path) == 0
            status = "local file is empty: $new_path"
        end

        if status == "ok"
            push!(rows, (
                old_name = old_name,
                new_path = new_path,
                file_id = f["dataFile"]["id"],
                directory_label = get(f, "directoryLabel", ""),
                description = get(f, "description", ""),
                categories = get(f, "categories", String[]),
                dv_md5 = dv_file_checksum(f["dataFile"])[2],
                local_md5 = local_checksum(new_path, dv_file_checksum(f["dataFile"])[1]),
                local_size = filesize(new_path),
                status = status,
            ))
        else
            push!(rows, (
                old_name = old_name,
                new_path = new_path,
                file_id = missing,
                directory_label = missing,
                description = missing,
                categories = missing,
                dv_md5 = missing,
                local_md5 = missing,
                local_size = missing,
                status = status,
            ))
        end
    end
    DataFrame(rows)
end

"""
    dv_replace_files(doi, replacements; dry_run = true, base_url = dvserver(), api_token = dvtoken(), force_replace = false, sleep_between = 0.5)

Replace one or more files on an existing Dataverse deposit, keyed off the
current filename (or `"directoryLabel/filename"` if the bare name is
ambiguous) — matching the "Replace" button in the Dataverse UI, including
moving a published dataset back to draft. Never publishes.

`replacements` maps `old_name => new_local_path`. Note that Dataverse takes
the file's displayed filename from the *new* upload, not the old one — if
`basename(new_local_path)` differs from `old_name`'s filename, the file
will show up under the new name after replacement (directoryLabel is still
preserved regardless).

# Keyword arguments
- `dry_run::Bool=true`: when true (default), resolves and validates every
  requested replacement and returns the plan as a DataFrame — nothing is
  written to Dataverse. Pass `dry_run=false` to actually execute.
- `base_url`/`api_token`: default to production Harvard Dataverse. Pass
  `base_url=dvdemoserver(), api_token=dvdemotoken()` to test against the
  demo sandbox instead.
- `force_replace::Bool=false`: passed through as Dataverse's `forceReplace`
  — set true only if you expect (and accept) a mimetype change.

Rows that fail validation (file not found, ambiguous name, missing local
file) are reported but never attempted, even with `dry_run=false`.
"""
function dv_replace_files(doi::AbstractString, replacements::AbstractDict{<:AbstractString, <:AbstractString};
                           dry_run::Bool = true, base_url::String = dvserver(), api_token::String = dvtoken(),
                           force_replace::Bool = false, sleep_between::Real = 0.5)
    plan = _dv_resolve_replacements(doi, replacements; base_url, api_token)
    pretty_table(plan, header = names(plan))

    n_errors = count(!=("ok"), plan.status)
    n_errors > 0 && @warn "$n_errors of $(nrow(plan)) replacement(s) failed validation and will be skipped."

    if dry_run
        @info "dry_run=true — nothing written. Re-run with dry_run=false to execute the $(nrow(plan) - n_errors) valid replacement(s)."
        return plan
    end

    headers = Dict("X-Dataverse-key" => api_token)
    result_status = Vector{String}(undef, nrow(plan))
    directory_ok  = Vector{Union{Bool,Missing}}(missing, nrow(plan))
    md5_ok        = Vector{Union{Bool,Missing}}(missing, nrow(plan))

    for (i, r) in enumerate(eachrow(plan))
        if r.status != "ok"
            result_status[i] = "skipped: $(r.status)"
            continue
        end

        json_data = Dict{String, Any}(
            "description" => r.description,
            "categories" => r.categories,
            "forceReplace" => force_replace,
        )
        isempty(r.directory_label) || (json_data["directoryLabel"] = r.directory_label)

        io = open(r.new_path)
        try
            form = HTTP.Form(Dict(
                "file" => HTTP.Multipart(basename(r.new_path), io, "application/octet-stream"),
                "jsonData" => JSON.json(json_data),
            ))
            resp = HTTP.post("$(base_url)/api/files/$(r.file_id)/replace", headers, form; status_exception = false, retry = false)
            body = JSON.parse(String(resp.body); dicttype=Dict)

            if resp.status == 200 && body["status"] == "OK"
                new_file = body["data"]["files"][1]
                directory_ok[i] = get(new_file, "directoryLabel", "") == r.directory_label
                # Re-hash locally under whatever algorithm the instance reports
                # rather than trusting the plan's precomputed digest: the plan
                # is built before upload, so on an instance whose algorithm
                # isn't MD5 the two would never match.
                dv_algo, dv_digest = dv_file_checksum(new_file["dataFile"])
                md5_ok[i] = dv_digest == local_checksum(r.new_path, dv_algo)
                result_status[i] = "ok"
            else
                result_status[i] = "API error ($(resp.status)): $(get(body, "message", String(resp.body)))"
            end
        catch e
            result_status[i] = "exception: $e"
        finally
            close(io)
        end

        sleep(sleep_between)
    end

    plan.result = result_status
    plan.directory_label_verified = directory_ok
    plan.md5_verified = md5_ok

    pretty_table(plan, header = names(plan))
    n_ok = count(==("ok"), result_status)
    @info "$n_ok of $(nrow(plan)) replacement(s) succeeded. Dataset is now in draft — review and publish manually when ready."

    plan
end

"""
    _dv_resolve_additions(doi, additions; base_url, api_token)

Validate each `relative_path => new_local_path` pair in `additions` before
adding it to `doi` as a brand-new file. `relative_path` (e.g.
`"outputs/stats/foo.csv"`) determines the file's `directoryLabel` (the
directory portion) and its filename. Refuses (with a clear `status`) any
path that already exists in the dataset — that's what
[`dv_replace_files`](@ref) is for — or whose local file is missing/empty.
Nothing is written to Dataverse at this stage.
"""
function _dv_resolve_additions(doi::AbstractString, additions::AbstractDict{<:AbstractString, <:AbstractString};
                                base_url::String = dvserver(), api_token::String = dvtoken())
    files = dv_get_dataset_files(doi; base_url, api_token)
    existing = Set{String}()
    for f in files
        dirlabel = get(f, "directoryLabel", "")
        fname = f["dataFile"]["filename"]
        push!(existing, isempty(dirlabel) ? fname : "$(dirlabel)/$(fname)")
    end

    rows = NamedTuple[]
    for (rel_path, new_path) in additions
        status = "ok"
        if rel_path in existing
            status = "already exists in dataset — use dv_replace_files instead"
        elseif !isfile(new_path)
            status = "local file not found: $new_path"
        elseif filesize(new_path) == 0
            status = "local file is empty: $new_path"
        end

        dirlabel = dirname(rel_path)
        fname = basename(rel_path)

        if status == "ok"
            push!(rows, (
                rel_path = rel_path,
                new_path = new_path,
                directory_label = dirlabel,
                filename = fname,
                local_md5 = bytes2hex(md5(read(new_path))),
                local_size = filesize(new_path),
                status = status,
            ))
        else
            push!(rows, (
                rel_path = rel_path,
                new_path = new_path,
                directory_label = missing,
                filename = missing,
                local_md5 = missing,
                local_size = missing,
                status = status,
            ))
        end
    end
    DataFrame(rows)
end

"""
    dv_add_files(doi, additions; dry_run = true, base_url = dvserver(), api_token = dvtoken(), sleep_between = 0.5)

Add one or more brand-new files to an existing Dataverse deposit (as
opposed to [`dv_replace_files`](@ref), which swaps the content of a file
that's already there). `additions` maps `relative_path => new_local_path`,
e.g. `"outputs/stats/table4_metadata.csv" => "/local/.../table4_metadata.csv"`
— the directory portion of `relative_path` becomes the file's
`directoryLabel`. Moves a published dataset back to draft, same as
[`dv_replace_files`](@ref). Never publishes.

# Keyword arguments
- `dry_run::Bool=true`: when true (default), resolves and validates every
  requested addition and returns the plan as a DataFrame — nothing is
  written to Dataverse. Pass `dry_run=false` to actually execute.
- `base_url`/`api_token`: default to production Harvard Dataverse. Pass
  `base_url=dvdemoserver(), api_token=dvdemotoken()` to test against the
  demo sandbox instead.

Rows that fail validation (already exists, missing local file) are
reported but never attempted, even with `dry_run=false`.
"""
function dv_add_files(doi::AbstractString, additions::AbstractDict{<:AbstractString, <:AbstractString};
                       dry_run::Bool = true, base_url::String = dvserver(), api_token::String = dvtoken(),
                       sleep_between::Real = 0.5)
    plan = _dv_resolve_additions(doi, additions; base_url, api_token)
    pretty_table(plan, header = names(plan))

    n_errors = count(!=("ok"), plan.status)
    n_errors > 0 && @warn "$n_errors of $(nrow(plan)) addition(s) failed validation and will be skipped."

    if dry_run
        @info "dry_run=true — nothing written. Re-run with dry_run=false to execute the $(nrow(plan) - n_errors) valid addition(s)."
        return plan
    end

    headers = Dict("X-Dataverse-key" => api_token)
    result_status = Vector{String}(undef, nrow(plan))
    new_file_id   = Vector{Union{Int,Missing}}(missing, nrow(plan))
    directory_ok  = Vector{Union{Bool,Missing}}(missing, nrow(plan))
    md5_ok        = Vector{Union{Bool,Missing}}(missing, nrow(plan))

    for (i, r) in enumerate(eachrow(plan))
        if r.status != "ok"
            result_status[i] = "skipped: $(r.status)"
            continue
        end

        json_data = Dict{String, Any}("description" => "")
        isempty(r.directory_label) || (json_data["directoryLabel"] = r.directory_label)

        io = open(r.new_path)
        try
            form = HTTP.Form(Dict(
                "file" => HTTP.Multipart(r.filename, io, "application/octet-stream"),
                "jsonData" => JSON.json(json_data),
            ))
            resp = HTTP.post("$(base_url)/api/datasets/:persistentId/add?persistentId=$(doi)", headers, form; status_exception = false, retry = false)
            body = JSON.parse(String(resp.body); dicttype=Dict)

            if resp.status == 200 && body["status"] == "OK"
                new_file = body["data"]["files"][1]
                new_file_id[i] = new_file["dataFile"]["id"]
                directory_ok[i] = get(new_file, "directoryLabel", "") == r.directory_label
                # Re-hash locally under whatever algorithm the instance reports
                # rather than trusting the plan's precomputed digest: the plan
                # is built before upload, so on an instance whose algorithm
                # isn't MD5 the two would never match.
                dv_algo, dv_digest = dv_file_checksum(new_file["dataFile"])
                md5_ok[i] = dv_digest == local_checksum(r.new_path, dv_algo)
                result_status[i] = "ok"
            else
                result_status[i] = "API error ($(resp.status)): $(get(body, "message", String(resp.body)))"
            end
        catch e
            result_status[i] = "exception: $e"
        finally
            close(io)
        end

        sleep(sleep_between)
    end

    plan.new_file_id = new_file_id
    plan.result = result_status
    plan.directory_label_verified = directory_ok
    plan.md5_verified = md5_ok

    pretty_table(plan, header = names(plan))
    n_ok = count(==("ok"), result_status)
    @info "$n_ok of $(nrow(plan)) addition(s) succeeded. Dataset is now in draft — review and publish manually when ready."

    plan
end

"""
    backfill_paper_dois(; dry_run = true, base_url = dvserver(), api_token = dvtoken(), sleep_between = 0.5)

Monthly backfill for the "paper DOI not known at deposit time" gap: for every
published package (`papers.status == "published_package"`) missing
`doi_paper`, resolve the journal article's DOI via Crossref
([`dv_jpe_journal_articles`](@ref) + [`dv_match_article`](@ref)) and, once
found, write it into the dataset's `publication` metadata field on Dataverse
and record it locally ([`insert_paper_doi!`](@ref)).

Some packages already carry a manually-set `publicationRelationType`
(e.g. "IsSupplementTo") on their `publication` field from deposit time;
others have none. This function preserves whatever is already there —
it only fills/overwrites `publicationIDType`, `publicationIDNumber`,
`publicationURL`, and refreshes `publicationCitation` (dropping "Forthcoming"
wording now that the real citation is known). It never invents a relation
type the DE didn't already set.

# Keyword arguments
- `dry_run::Bool=true`: when true (default), only resolves matches and
  returns the plan — nothing is written to Dataverse or the local DB. Pass
  `dry_run=false` to execute.
- `base_url`/`api_token`: default to production Harvard Dataverse.

For each match, writes the updated `publication` metadata block via
`editMetadata` (creating a new draft version) then immediately publishes it
as a minor version bump (e.g. 1.0 -> 1.1).
"""
function backfill_paper_dois(; dry_run::Bool = true, base_url::String = dvserver(), api_token::String = dvtoken(), sleep_between::Real = 0.5)
    papers = db_df("papers")
    todo = filter(r -> r.status == "published_package" && ismissing(r.doi_paper), papers)

    if isempty(todo)
        @info "No published packages missing a paper DOI."
        return DataFrame()
    end

    @info "fetching JPE journal table of contents from Crossref..."
    articles = dv_jpe_journal_articles()
    all_datasets = dv_fetch_all_datasets(subtree = "JPE", include_size = false)
    headers = Dict("X-Dataverse-key" => api_token)

    rows = NamedTuple[]
    for r in eachrow(todo)
        idx = findfirst(x -> x["global_id"] == r.doi, all_datasets)
        if isnothing(idx)
            push!(rows, (paper_id = r.paper_id, package_doi = r.doi, article_doi = missing, relation_type = missing, citation = missing, status = "package_not_found_on_dataverse"))
            continue
        end
        item = all_datasets[idx]
        article_doi = dv_match_article(item, articles)
        if ismissing(article_doi)
            push!(rows, (paper_id = r.paper_id, package_doi = r.doi, article_doi = missing, relation_type = missing, citation = missing, status = "no_article_match"))
            continue
        end
        art_row = only(filter(a -> a.doi == article_doi, articles))
        author_str = join(titlecase.(art_row.authors), ", ")
        citation = "$author_str. $(year(art_row.pub_date)). \"$(art_row.title)\" <i>J.P.E.</i> https://doi.org/$(article_doi)"

        existing_relation_type = missing
        try
            meta = dv_get_dataset_metadata(r.doi)
            cf = meta["metadataBlocks"]["citation"]["fields"]
            pub_field = findfirst(f -> f["typeName"] == "publication", cf)
            if !isnothing(pub_field) && !isempty(cf[pub_field]["value"])
                existing = cf[pub_field]["value"][1]
                if haskey(existing, "publicationRelationType")
                    existing_relation_type = existing["publicationRelationType"]["value"]
                end
            end
        catch e
            @warn "could not read existing publication metadata for $(r.doi), proceeding without preserving relation type" exception=e
        end

        push!(rows, (paper_id = r.paper_id, package_doi = r.doi, article_doi = article_doi, relation_type = existing_relation_type, citation = citation, status = "matched"))
    end

    plan = DataFrame(rows)
    pretty_table(plan, header = names(plan))

    if dry_run
        @info "dry_run=true — nothing written. Re-run with dry_run=false to execute the $(count(==("matched"), plan.status)) matched update(s)."
        return plan
    end

    result_status = Vector{String}(undef, nrow(plan))

    for (i, r) in enumerate(eachrow(plan))
        if r.status != "matched"
            result_status[i] = "skipped: $(r.status)"
            continue
        end

        value = Dict{String, Any}(
            "publicationCitation" => Dict("typeName" => "publicationCitation", "typeClass" => "primitive", "multiple" => false, "value" => r.citation),
            "publicationIDType"   => Dict("typeName" => "publicationIDType", "typeClass" => "controlledVocabulary", "multiple" => false, "value" => "doi"),
            "publicationIDNumber" => Dict("typeName" => "publicationIDNumber", "typeClass" => "primitive", "multiple" => false, "value" => r.article_doi),
            "publicationURL"      => Dict("typeName" => "publicationURL", "typeClass" => "primitive", "multiple" => false, "value" => "https://doi.org/$(r.article_doi)"),
        )
        if !ismissing(r.relation_type)
            value["publicationRelationType"] = Dict("typeName" => "publicationRelationType", "typeClass" => "controlledVocabulary", "multiple" => false, "value" => r.relation_type)
        end
        field = Dict("typeName" => "publication", "typeClass" => "compound", "multiple" => true, "value" => [value])
        body = Dict("fields" => [field])

        try
            resp = HTTP.put(
                "$(base_url)/api/datasets/:persistentId/editMetadata?persistentId=$(r.package_doi)&replace=true",
                headers, JSON.json(body); status_exception = false, retry = false,
            )
            parsed = JSON.parse(String(resp.body); dicttype=Dict)
            if resp.status == 200 && parsed["status"] == "OK"
                pub_resp = HTTP.post(
                    "$(base_url)/api/datasets/:persistentId/actions/:publish?persistentId=$(r.package_doi)&type=minor",
                    headers; status_exception = false, retry = false,
                )
                pub_parsed = JSON.parse(String(pub_resp.body); dicttype=Dict)
                if pub_resp.status == 200 && pub_parsed["status"] == "OK"
                    insert_paper_doi!(r.paper_id, r.article_doi)
                    result_status[i] = "ok"
                else
                    result_status[i] = "metadata written but publish failed ($(pub_resp.status)): $(get(pub_parsed, "message", String(pub_resp.body)))"
                end
            else
                result_status[i] = "API error ($(resp.status)): $(get(parsed, "message", String(resp.body)))"
            end
        catch e
            result_status[i] = "exception: $e"
        end

        sleep(sleep_between)
    end

    plan.result = result_status
    pretty_table(plan, header = names(plan))
    n_ok = count(==("ok"), result_status)
    @info "$n_ok of $(nrow(plan)) paper DOI(s) written and published."

    plan
end

# z =JPE.dv_get_dataset_metadata("doi:10.7910/DVN/VXR3XB")



# Read your API token
# token = ENV["JPE_DV"]
# doi = "doi:10.7910/DVN/78W8M6"

# dataset = get_dataset_by_doi(doi, token)
# doi = "doi:10.7910/DVN/FJZVDK"