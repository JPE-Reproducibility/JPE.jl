
# Stage C LLM claims extraction (JPE-Reproducibility/JPE.jl#29).
#
# Flattening the paper's LaTeX source is deterministic and lives in
# PackageScanner.jl (extract_latex_text); that package is not a direct JPE.jl
# dependency (same reason as the PackageScanner precheck step: it only runs
# inside JULIA_RUNNER_ENV, see write_runner_script), so we shell out to that
# environment for the flattening step too, then shell out separately to the
# `claude` CLI (the JPE Claude Pro account, via CLAUDE_CONFIG_DIR -- there is
# no ANTHROPIC_API_KEY) for the actual extraction call.
#
# The actual claude-CLI-calling helpers (schema, prompt, cmd builder, runner)
# live in PackageScanner.jl (`run_claude_claims_extraction`, `find_paper_pdf`,
# etc. -- see JPE-Reproducibility/PackageScanner.jl#21 and this repo's #54):
# ported there from this file's former `claims_runner_helpers.jl` sibling so
# both JPE.jl and the generated runner_precheck.jl script (see
# write_runner_script in preprocess.jl, JPE-Reproducibility/JPE.jl#34) call
# the same real functions instead of splicing source text. Everything below
# is JPE.jl-local only (DB access, interactive disambiguation).

"""
    find_paper_source_dir(author_dir::String, appendices_dir::String)

Pick which local Dropbox folder to search for the paper's LaTeX source:
prefer `paper-author/` (clean author upload, JPE-Reproducibility/JPE.jl#30)
if it contains any `.tex` file at all, else fall back to `paper-appendices/`
(the legacy/mixed dump -- still the only option for in-flight papers that
predate #30).
"""
function find_paper_source_dir(author_dir::String, appendices_dir::String)
    has_tex(dir) = isdir(dir) && any(endswith(lowercase(f), ".tex") for (_, _, files) in walkdir(dir) for f in files)
    has_tex(author_dir) && return author_dir
    return appendices_dir
end

"""
    has_any_content(dir::String) -> Bool

True iff `dir` exists and contains at least one entry. Used to detect
"nothing was uploaded here" as distinct from "a .tex isn't directly
visible yet because it's still zipped up" (see `find_paper_source_round`).
"""
has_any_content(dir::String) = isdir(dir) && !isempty(readdir(dir))

"""
    find_paper_source_round(dbox_apps_root, journal, paper_slug, current_round)

Most papers do NOT resubmit the full paper + LaTeX source on a revision
round -- only the replication package changes round over round, so
`current_round`'s `paper-author/`/`paper-appendices/` are typically empty
past round 1. `preprocess()` used to mint a Dropbox link straight to
`current_round`'s folders regardless, silently producing a link to nothing
and a Stage C report of "no paper source available" even though the real
paper sits one or more rounds back.

Walks backward from `current_round` to round 1, applying
`find_paper_source_dir`'s author-over-appendices preference within each
round, and returns the first round where *either* subfolder has any
content at all -- content, not necessarily a bare `.tex` file: it may be
a zip that still needs unpacking (see the nested-zip handling in
`write_runner_script`'s paper-source fetch step).

Returns `(dir, round, subfolder)` for the first round with content found,
or `nothing` if no round from `current_round` down to 1 has anything.
"""
function find_paper_source_round(dbox_apps_root::String, journal::String, paper_slug::String, current_round::Integer)
    for round in current_round:-1:1
        author_dir = joinpath(dbox_apps_root, journal, paper_slug, string(round), "paper-author")
        appendices_dir = joinpath(dbox_apps_root, journal, paper_slug, string(round), "paper-appendices")
        (has_any_content(author_dir) || has_any_content(appendices_dir)) || continue
        chosen = find_paper_source_dir(author_dir, appendices_dir)
        subfolder = chosen == author_dir ? "paper-author" : "paper-appendices"
        return (dir = chosen, round = round, subfolder = subfolder)
    end
    return nothing
end

"""
    build_extract_paper_text_script(dir, out_json; main_files = nothing)

The Julia source run inside `JULIA_RUNNER_ENV` to call
`PackageScanner.extract_latex_text(dir; main_files)` and write its result as
JSON to `out_json`. Split out from `extract_paper_text` so the generated
script text is testable without actually running Julia/PackageScanner.
"""
function build_extract_paper_text_script(dir::String, out_json::String; main_files::Union{Nothing,Vector{String}} = nothing)
    main_files_expr = isnothing(main_files) ? "nothing" : "[" * join(repr.(main_files), ",") * "]"
    """
    using PackageScanner, JSON
    r = PackageScanner.extract_latex_text($(repr(dir)); main_files = $main_files_expr)
    open($(repr(out_json)), "w") do io
        JSON.print(io, Dict(
            "text" => r.text,
            "roots" => r.roots,
            "unresolved" => [collect(u) for u in r.unresolved],
            "ambiguous" => r.ambiguous,
        ))
    end
    """
end

"""
    extract_paper_text(dir::String; main_files = nothing)

Shell out to `JULIA_RUNNER_ENV` to flatten the paper's LaTeX source at `dir`
(see `PackageScanner.extract_latex_text`). Returns the same named tuple shape:
`(text, roots, unresolved, ambiguous)`.
"""
function extract_paper_text(dir::String; main_files::Union{Nothing,Vector{String}} = nothing)
    haskey(ENV, "JULIA_RUNNER_ENV") || error("JULIA_RUNNER_ENV not set")

    out_json = tempname() * ".json"
    script = build_extract_paper_text_script(dir, out_json; main_files = main_files)

    run(`julia --project=$(ENV["JULIA_RUNNER_ENV"]) -e $script`)

    result = JSON.parsefile(out_json)
    rm(out_json, force = true)

    return (
        text = result["text"],
        roots = result["roots"],
        unresolved = [Tuple(u) for u in result["unresolved"]],
        ambiguous = result["ambiguous"],
    )
end

"""
    build_extract_pdf_text_script(pdf_path, out_json)

The Julia source run inside `JULIA_RUNNER_ENV` to call
`PackageScanner.extract_pdf_text(pdf_path)` and write its result as JSON to
`out_json`. Mirrors `build_extract_paper_text_script`'s split for the same
testability reason -- generated script text testable without actually
running Julia/PackageScanner.
"""
function build_extract_pdf_text_script(pdf_path::String, out_json::String)
    """
    using PackageScanner, JSON
    r = PackageScanner.extract_pdf_text($(repr(pdf_path)))
    open($(repr(out_json)), "w") do io
        JSON.print(io, Dict(
            "text" => r.text,
            "roots" => r.roots,
            "unresolved" => [collect(u) for u in r.unresolved],
            "ambiguous" => r.ambiguous,
        ))
    end
    """
end

"""
    extract_paper_pdf_text(pdf_path::String)

Shell out to `JULIA_RUNNER_ENV` to extract text from the paper's compiled
PDF at `pdf_path` (see `PackageScanner.extract_pdf_text`) -- the Stage C
fallback used by `extract_paper_claims` when `extract_paper_text` found no
`.tex` root at all. Returns the same named tuple shape as
`extract_paper_text`: `(text, roots, unresolved, ambiguous)`.
"""
function extract_paper_pdf_text(pdf_path::String)
    haskey(ENV, "JULIA_RUNNER_ENV") || error("JULIA_RUNNER_ENV not set")

    out_json = tempname() * ".json"
    script = build_extract_pdf_text_script(pdf_path, out_json)

    run(`julia --project=$(ENV["JULIA_RUNNER_ENV"]) -e $script`)

    result = JSON.parsefile(out_json)
    rm(out_json, force = true)

    return (
        text = result["text"],
        roots = result["roots"],
        unresolved = [Tuple(u) for u in result["unresolved"]],
        ambiguous = result["ambiguous"],
    )
end

"""
    unzip_nested_paper_source(src_dir::String) -> String

Authors often upload the paper source as a top-level ZIP (e.g. "Paper TEX
file.zip") rather than loose files, sometimes alongside an unrelated ZIP of
PDFs from a different uploader. `find_paper_source_dir`/`extract_paper_text`
only look at files actually sitting in `src_dir`, so an unexpanded ZIP looks
like an empty paper source to them.

Mirrors the nested-ZIP handling in `write_runner_script` (preprocess.jl):
copies everything else into a fresh temp dir, then unzips every top-level
`.zip` into it. Returns `src_dir` unchanged if it has no top-level ZIPs.
"""
function unzip_nested_paper_source(src_dir::String)
    isdir(src_dir) || return src_dir
    zips = filter(f -> isfile(f) && endswith(lowercase(f), ".zip"), readdir(src_dir; join = true))
    isempty(zips) && return src_dir

    dest = mktempdir()
    for f in readdir(src_dir; join = true)
        endswith(lowercase(f), ".zip") || cp(f, joinpath(dest, basename(f)); force = true)
    end
    for z in zips
        try
            run(`unzip -oq $z -d $dest`)
        catch e
            @warn "unzip of $z exited non-zero (may still be okay)" exception = e
        end
    end
    return dest
end

"""
    resolve_main_files(dir::String, main_files::Vector{String}) -> Vector{String}

`extract_paper_claims`'s documented recovery flow asks the caller to re-run
with `main_files=[...]` after seeing an "ambiguous" warning. Since
`unzip_nested_paper_source` extracts into a fresh `mktempdir()` on every
call, any absolute path reported by one call is already gone by the next --
so this resolves each entry of `main_files` against the *current* call's
`dir` instead of requiring the caller to guess next call's temp path.

Each entry may be an existing absolute path (used as-is) or a bare filename
/ relative suffix (e.g. `"Paper.tex"`, `"src/Paper.tex"`), resolved by
searching `dir` for a file whose path ends with it. Errors if an entry
matches zero or more than one file.
"""
function resolve_main_files(dir::String, main_files::Vector{String})
    isdir(dir) || error("paper source dir $dir does not exist")
    resolved = String[]
    for mf in main_files
        if isfile(mf)
            push!(resolved, mf)
            continue
        end
        candidates = [joinpath(root, f) for (root, _, files) in walkdir(dir) for f in files
                      if f == mf || endswith(joinpath(root, f), "/" * mf)]
        unique!(candidates)
        isempty(candidates) && error("main_files entry \"$mf\" not found under $dir")
        length(candidates) > 1 && error("main_files entry \"$mf\" matched multiple files under $dir: $candidates")
        push!(resolved, candidates[1])
    end
    return resolved
end

"""
    extract_paper_claims(paperID; round = nothing, out_dir, force = false, main_files = nothing)

Stage C claims extraction: locate the paper's LaTeX source (preferring
`paper-author/`, falling back to `paper-appendices/`), flatten it, and run
the headless claims-extraction call. Writes `claims.json` into `out_dir`;
if it already exists there and `force = false`, returns the cached content
without re-running anything (this is the cache check `preprocess` relies on
to avoid re-spending on an unchanged paper).

If LaTeX source discovery is ambiguous (multiple candidate main files),
prompts interactively for which to use, re-resolves, and proceeds. If no
`.tex` source is found at all, falls back to a PDF under `dir` (see
`PackageScanner.find_paper_pdf`/`extract_paper_pdf_text`) if one exists;
warns and returns `nothing` only if neither a `.tex` nor a `.pdf` source
can be found.

`main_files`, if given, may be bare filenames (e.g. `"Paper.tex"`) rather
than absolute paths -- they're resolved against the freshly-unzipped `dir`
by `resolve_main_files` before use, since the paper source may live inside
a ZIP extracted to a new temp dir on every call (see
`unzip_nested_paper_source`).
"""
function extract_paper_claims(paperID; round = nothing, out_dir::String, force::Bool = false,
                               main_files::Union{Nothing,Vector{String}} = nothing)
    claims_path = joinpath(out_dir, "claims.json")
    if isfile(claims_path) && !force
        @info "claims.json already exists at $claims_path, skipping (force=true to redo)"
        return JSON.parsefile(claims_path)
    end

    p = db_filter_paper(paperID)
    nrow(p) == 1 || error("paper $paperID not found or ambiguous")
    round = isnothing(round) ? p[1, :round] : round

    it = db_filter_iteration(paperID, round)
    nrow(it) == 1 || error("no iteration found for $paperID round $round")
    r = it[1, :]

    author_dir = unzip_nested_paper_source(string(ENV["JPE_DBOX_APPS"], r.paper_source_path))
    appendices_dir = unzip_nested_paper_source(string(ENV["JPE_DBOX_APPS"], r.paper_path))
    dir = find_paper_source_dir(author_dir, appendices_dir)

    main_files = isnothing(main_files) ? nothing : resolve_main_files(dir, main_files)
    result = extract_paper_text(dir; main_files = main_files)

    if result.ambiguous
        println(">>> Multiple candidate main .tex files found for $paperID round $round:")
        for (i, root) in enumerate(result.roots)
            println("  $i) $root")
        end
        menu = RadioMenu(vcat(["use ALL of the above (main + appendix)"], result.roots,
                               ["skip -- ambiguous, decide manually later"]))
        choice = request(menu)
        if choice == 1
            main_files = result.roots
        elseif choice == length(result.roots) + 2
            @warn "skipped claims extraction for $paperID round $round -- ambiguous tex roots, not disambiguated"
            return nothing
        else
            main_files = [result.roots[choice - 1]]
        end
        result = extract_paper_text(dir; main_files = main_files)
    end

    if isempty(result.roots)
        pdf_path = PackageScanner.find_paper_pdf(dir)
        if isnothing(pdf_path)
            @warn "no .tex or .pdf source found for $paperID round $round under $dir -- skipping claims extraction"
            return nothing
        end
        @info "no .tex source found for $paperID round $round -- falling back to PDF at $pdf_path"
        result = extract_paper_pdf_text(pdf_path)
    end

    mkpath(out_dir)
    text_path = joinpath(tempdir(), "$(paperID)-$(round)-flattened.tex")
    write(text_path, result.text)

    extraction = PackageScanner.run_claude_claims_extraction(text_path)
    @info "claims extraction cost for $paperID round $round: \$$(extraction.cost_usd)"

    open(claims_path, "w") do io
        JSON.print(io, extraction.claims, 2)
    end

    rm(text_path, force = true)

    return extraction.claims
end
