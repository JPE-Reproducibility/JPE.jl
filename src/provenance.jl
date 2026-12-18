# Raw-data provenance: DB-backed manual/force-rerun entry point.
#
# The stage itself (lineage map, prompt, schema, `claude -p` call, severity,
# report) lives in PackageScanner.jl (`data_lineage`, `run_claude_provenance`,
# `render_provenance_report`), so the generated runner_precheck.jl (see
# write_runner_script, `do_provenance`) and this function call the same code.
# This is for a DE-triggered run after the fact: a paper preprocessed before
# the stage existed, or with `run_provenance = false`, or a
# `force = true` redo.

"""
    run_paper_provenance(paperID; round = nothing, force = false)

Run the raw-data provenance stage for a paper and write `provenance.json` and
`report-provenance.md` into its `generated/` folder.

Works on the COMPLETE package from the paper's local Dropbox
`replication-package/` folder (see `resolve_full_package_dir`), never the repo
checkout, whose `.gitignore` drops data files. The lineage map
(`data-lineage.md`) is rebuilt in a scratch folder from that package, since a
paper preprocessed before this stage existed has none. Stage C's
`claims.json`, if present in `generated/`, supplies the paper's own data
sources.

If `provenance.json` already exists and `force = false`, returns it without
re-running the (paid) `claude` call.

Does NOT auto-commit/push: review the report first.
"""
function run_paper_provenance(paperID; round = nothing, force::Bool = false)
    r, repo_path = gh_pull(paperID; round = round)
    use_round = isnothing(round) ? r.round : round
    gen_dir = joinpath(repo_path, "generated")
    json_path = joinpath(gen_dir, "provenance.json")
    report_path = joinpath(gen_dir, "report-provenance.md")

    if isfile(json_path) && !force
        @info "provenance.json already exists at $json_path, skipping (force=true to redo)"
        return JSON.parsefile(json_path)
    end

    dbox_pkg_dir = joinpath(ENV["JPE_DBOX_APPS"], r.journal, r.paper_slug, string(use_round), "replication-package")
    package_dir, is_scratch = resolve_full_package_dir(dbox_pkg_dir)
    content_dir = package_content_root(package_dir)
    work_dir = mktempdir()
    prov = try
        provenance_inputs!(work_dir, content_dir, gen_dir)
        PackageScanner.run_claude_provenance(content_dir, work_dir)
    finally
        rm(work_dir; recursive = true, force = true)
        is_scratch && rm(package_dir; recursive = true, force = true)
    end

    mkpath(gen_dir)
    open(json_path, "w") do io
        JSON.print(io, prov.result, 2)
    end
    write(report_path, PackageScanner.render_provenance_report(prov.result))

    @info provenance_log_message(paperID, use_round, prov.cost_usd, prov.result, report_path, repo_path)
    return prov.result
end

"""
    provenance_log_message(paperID, round, cost_usd, result, report_path, repo_path) -> String

The summary logged after a manual provenance run. High/medium counts come from
`PackageScanner.provenance_totals`, the same numbers as the report's verdict:
per-input severities plus the package-level findings (cited sources with no
input, imputation statement, random draws in data-construction code).
"""
function provenance_log_message(paperID, round, cost_usd, result::AbstractDict, report_path, repo_path)
    t = PackageScanner.provenance_totals(result)
    n_inputs = length(result["inputs"])
    """
    Provenance stage complete for $paperID round $round, cost \$$(cost_usd):
    $(t["High"]) high, $(t["Medium"]) medium (same counts as the report's verdict) across $n_inputs input(s);
    $(t["unbacked_sources"]) cited source(s) with no input in the code; imputation statement: $(t["imputation"]);
    random draws in data-construction code: $(t["rng"]).
    Report at: $report_path

    Review it, then commit and push yourself:
      cd $repo_path && git add generated/provenance.json generated/report-provenance.md
      git commit -m "Raw-data provenance" && git push
    """
end

"""
    provenance_inputs!(work_dir, package_dir, gen_dir) -> work_dir

Fill `work_dir` with what `PackageScanner.run_claude_provenance` reads from
its `gen_dir` argument: a fresh `data-lineage.md` built from `package_dir`,
and a copy of `gen_dir/claims.json` if it exists.
"""
function provenance_inputs!(work_dir::String, package_dir::String, gen_dir::String)
    manifests = mkpath(joinpath(work_dir, "manifests"))
    codefiles = PackageScanner.classify_files(package_dir, "code", manifests)
    datafiles = PackageScanner.classify_files(package_dir, "data", manifests)
    refs = PackageScanner.data_dependency_audit(datafiles, codefiles, manifests)
    lineage = PackageScanner.data_lineage(datafiles, codefiles; references = refs)
    write(joinpath(work_dir, "data-lineage.md"), PackageScanner.render_lineage(lineage, package_dir))
    claims = joinpath(gen_dir, "claims.json")
    isfile(claims) && cp(claims, joinpath(work_dir, "claims.json"); force = true)
    return work_dir
end

"""
    package_content_root(dir) -> String

Descend from `dir` through folders that contain nothing but a single
subfolder (ignoring dotfiles and `__MACOSX`), e.g. the per-archive scratch
folder `resolve_full_package_dir` creates ("Author - Package_X/") and a
zip's own top folder ("replication_package/"). Reported paths then start at
the package's real content instead of carrying those wrappers.
"""
function package_content_root(dir::String)
    while true
        entries = filter(e -> !startswith(e, ".") && e != "__MACOSX", readdir(dir))
        length(entries) == 1 && isdir(joinpath(dir, only(entries))) || return dir
        dir = joinpath(dir, only(entries))
    end
end
