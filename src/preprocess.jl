
function preprocess(paperID; which_round = nothing, max_pkg_size_gb = 10, max_file_size_gb = 2, run_checks = true,
                     run_claims_extraction::Union{Nothing,Bool} = nothing, run_crosscheck::Bool = true,
                     run_provenance::Bool = true, run_plausibility::Bool = true)
        
    # get row from "iterations"
    p = db_filter_paper(paperID)
    round = if isnothing(which_round)
        p.round[1]
    else
        which_round
    end
    @info "preprocessing $paperID round $round"

    rt = db_filter_iteration(paperID, round)
    if nrow(rt) != 1
        error("can only get a single row here")
    end
    r = rt[1,:] # dataframerow

    # create a temp dir
    d = tempdir()
    repoloc = joinpath(d, string(paperID, "-", round))
    o = pwd()

    # a previous run may have left a local repo here (e.g. it crashed after
    # fetching the package but before pushing) — offer to reuse it instead of
    # blindly wiping and re-cloning, which would force a full re-download.
    existing_repo = isdir(repoloc) && isdir(joinpath(repoloc, ".git"))
    existing_package = existing_repo &&
        isdir(joinpath(repoloc, "replication-package")) &&
        !isempty(readdir(joinpath(repoloc, "replication-package")))
    reuse_repo = false
    if existing_repo
        println(">>> found existing local repo at $repoloc" * (existing_package ? " (package already fetched)" : ""))
        reuse_menu = RadioMenu(["reuse existing (skip re-clone/re-fetch)", "start fresh (delete & redo)"])
        reuse_repo = request(reuse_menu) == 1
    end

    cd(d)

    # clone branch current "round" (skipped when reusing an existing local repo)
    if !reuse_repo
        gh_clone_branch(r.gh_org_repo, "round$(round)", to = repoloc)
    end
    # NOTE: a previous preprocessing round may have left replication-package/
    # content committed on this branch (whatever wasn't .gitignore'd). We
    # deliberately do NOT clear it here: for gh-runner mode nothing in this
    # local clone re-fetches the package before the trigger push, so wiping
    # it here would just push a commit that deletes the previously-committed
    # code. It's only cleared (below, in the `local` branch) right before a
    # genuine local re-fetch, where it would otherwise let
    # runner_precheck.jl's "already_have_package" check skip that fetch.

    # Stage C claims extraction (JPE-Reproducibility/JPE.jl#29, folded into
    # the runner script itself by JPE-Reproducibility/JPE.jl#34 -- it used to
    # run here, eagerly, straight off the local Dropbox paper-appendices/
    # paper-author dirs, which meant it only ever worked in `local` mode and
    # needed a manual return trip in `gh-runner` mode. Now it runs inside
    # write_runner_script's generated script, against paper-source/ (fetched
    # by that same script, see the Dropbox link block below), so one
    # preprocess() call does it in either mode. Only the decision of
    # *whether* to run it stays here: skip if claims.json is already in this
    # round's cloned repo, else default on for round 1, else ask. An explicit
    # run_claims_extraction=true/false always wins.
    claims_cached = isfile(joinpath(repoloc, "generated", "claims.json"))
    do_claims = if !isnothing(run_claims_extraction)
        run_claims_extraction
    elseif claims_cached
        false
    elseif round == 1
        true
    else
        println(">>> Run paper claims extraction (Stage C) for $paperID round $round?")
        request(RadioMenu(["Yes", "No"])) == 1
    end

    # check size of replication packge on dropbox and decide what to do
    r.file_request_path_full = get_dbox_loc(r.journal, r.paper_slug, r.round, full = false)
    size_gb = dbox_get_folder_size(joinpath(r.file_request_path_full, "replication-package"))

    @info "package has $size_gb GB on dropbox."

    if size_gb > max_pkg_size_gb
        @info "Package exceeds max_pkg_size_gb ($max_pkg_size_gb GB)."
        println(">>> Want to show file listing? needs to sync dropbox first...")
        show_prompt = RadioMenu(["Yes","No"])
        if request(show_prompt) == 1
            pkg_path = joinpath(get_dbox_loc(r.journal, r.paper_slug, round, full = true), "replication-package")
            browse_package_contents(pkg_path)
        end
    end

    println("To disregard extracting very large files from zip, we have a safeguard:")
    println("max_file_size_gb is currently $(max_file_size_gb). Keep or change?")
    max_size_prompt = RadioMenu(["keep","change"])
    if request(max_size_prompt) == 2
        println("new value for max_file_size_gb:")
        max_file_size_gb = parse(Float64, readline())
    end

    println()
    println("any paths to exclude from data scanning?")
    scan_prompt = RadioMenu(["no - scan all","yes"])
    if request(scan_prompt) == 2
        println("give comma separated list of paths to exclude like")
        println("/path/one, /path/two, /path/three [no quotes]")
        no_data_scan = split(readline(), ",") .|> strip .|> String
        append!(no_data_scan, ["__MACOSX","renv"])
        @info "will no scan paths in $(no_data_scan)"
    else
        no_data_scan = ["__MACOSX","renv"]
    end

    # Automated referee review (refine.ink). Deliberately decoupled from the
    # rest of preprocess(): it's a slow (5-20+ min) external call that's
    # checked back on later via refine_check_referee_reviews(), not something the
    # local/gh-runner branches below wait on -- so a failure here is a
    # warning, not a reason to abort preprocessing.
    println()
    println(">>> Request automated referee review via refine.ink for $paperID round $round?")
    refine_prompt = RadioMenu(["Yes","No"])
    if request(refine_prompt) == 1
        try
            request_referee_review(paperID, round)
            @info "⏳ remember to run refine_check_referee_reviews() later (e.g. once a day, alongside monitor_file_requests()) to pick up the result"
        catch e
            @warn "Could not request referee review from refine.ink" exception=e
        end
    end


    # Create a public Dropbox shared link for the runner (and replicators) to
    # download the replication package via plain curl — no credentials needed.
    #
    # SECURITY UPGRADE PATH (dormant):
    #   To switch to password-protected links (two-factor security), replace
    #   dbox_link_at_path below with dbox_create_password_link, store the
    #   returned password in the DB (iterations.dropbox_password), add the
    #   dropbox_password_secret field to _variables.yml, and re-enable the 
    #   call to _show_dropbox_password_for_assignment in actions.jl.
    #   See PROPOSAL.md for the full spec.
    dropbox_path = "/" * joinpath(r.journal, r.paper_slug, string(r.round), "replication-package")
    @info "Creating public Dropbox link for $dropbox_path"
    link_url = dbox_link_at_path(dropbox_path, dbox_token, expiry = 15)
    isnothing(link_url) && error("dbox_link_at_path returned nothing for $dropbox_path — check Dropbox credentials and path")

    # Same mechanism, second link: the paper's LaTeX source, so the runner
    # (local or gh-runner) can fetch it too, not just the replication package.
    # Most papers do NOT resubmit the paper itself on a revision round --
    # only the replication package changes -- so round > 1's own
    # paper-author/paper-appendices are typically empty. find_paper_source_round
    # (JPE-Reproducibility/JPE.jl#<fallback>) walks backward to the most recent
    # round that actually has something, preferring paper-author/ (clean
    # author upload, #30) over paper-appendices/ (pre-#30 / journal-office
    # dump) within whichever round it lands on.
    found_paper_source = find_paper_source_round(ENV["JPE_DBOX_APPS"], r.journal, r.paper_slug, round)
    paper_source_round, paper_source_subfolder = if isnothing(found_paper_source)
        # Nothing at all, current round back to round 1 -- keep the old
        # current-round/paper-appendices default so the existing "no paper
        # source" skip behavior downstream is unchanged.
        (round, "paper-appendices")
    else
        (found_paper_source.round, found_paper_source.subfolder)
    end
    if paper_source_round != round
        @info "No paper source for round $round — using round $paper_source_round's $paper_source_subfolder/ instead"
    end
    paper_dropbox_path = "/" * joinpath(r.journal, r.paper_slug, string(paper_source_round), paper_source_subfolder)
    paper_source_dropbox_rel_path = get_case_id(r.journal, r.paper_slug, paper_source_round)
    @info "Creating public Dropbox link for $paper_dropbox_path"
    paper_link_url = dbox_link_at_path(paper_dropbox_path, dbox_token, expiry = 15)
    isnothing(paper_link_url) && error("dbox_link_at_path returned nothing for $paper_dropbox_path — check Dropbox credentials and path")

    # Permanent (no expiry) shared link to a per-round Dropbox folder that holds
    # full copies of any generated report file too large to embed in the repo
    # (e.g. a file listing capped by write_runner_script). Repos are private and
    # authors are never given repo/org access, so this Dropbox link is how they
    # actually see the full list -- the GitHub Actions artifact it used to point
    # to also expired after 90 days regardless of repo visibility.
    # `upload_text` on a not-yet-existing path creates the folder server-side,
    # so the link can be created immediately without waiting on Dropbox desktop
    # sync.
    large_reports_path = "/" * joinpath(r.journal, r.paper_slug, string(r.round), "large-reports")
    dbox_upload_text(joinpath(large_reports_path, ".keep"), "placeholder", dbox_token)
    large_reports_url = dbox_link_at_path(large_reports_path, dbox_token)
    isnothing(large_reports_url) && error("dbox_link_at_path returned nothing for $large_reports_path — check Dropbox credentials and path")

    # Create _variables.yml with all necessary info for the runner
    yaml_escape(s) = replace(string(s), "\"" => "\\\"")
    open(joinpath(repoloc, "_variables.yml"), "w") do io
        println(io, "title: \"$(yaml_escape(r.title))\"")
        println(io, "author: \"$(yaml_escape(r.surname_of_author))\"")
        println(io, "round: $(round)")
        println(io, "repo: \"$(r.github_url)\"")
        println(io, "paper_id: $(r.paper_id)")
        println(io, "journal: \"$(r.journal)\"")
        println(io, "paper_slug: \"$(r.paper_slug)\"")
        # Local fallback path (for local preprocessing)
        println(io, "dropbox_rel_path: \"$(get_case_id(r.journal, r.paper_slug, r.round))\"")
        println(io, "package_size_gb: $(size_gb)")
        println(io, "package_max_file_size_gb: $(max_file_size_gb)")
        println(io, "package_max_pkg_size_gb: $(max_pkg_size_gb)")
        println(io, "large_reports_url: \"$(large_reports_url)\"")
        println(io, "paper_source_subfolder: \"$(paper_source_subfolder)\"")
        println(io, "paper_source_round: $(paper_source_round)")
        # Separate from dropbox_rel_path (always the *package* round): the
        # local-fallback paper-source fetch needs the round paper_source_round
        # was actually found in, which may be an earlier round than this one.
        println(io, "paper_source_dropbox_rel_path: \"$(paper_source_dropbox_rel_path)\"")
    end

    # add a run badge to the README and change title
    update_readme(joinpath(repoloc,"README.md"), r.gh_org_repo, "# $(get_case_id(r.journal, r.paper_slug, r.round))")

    # Keep this repo's report template & CI workflow current with JPEtemplate.
    # Paper repos are only templated once, at creation (`gh repo create
    # --template ...`), and every subsequent round branches off the
    # *previous* round's branch, never off JPEtemplate again -- so without
    # this, template fixes never reach an already-created paper.
    sync_template_files!(repoloc)

    # Create runner script
    write_runner_script(repoloc, no_data_scan, run_checks = run_checks, do_claims = do_claims,
                         do_crosscheck = run_crosscheck && round == 1, do_provenance = run_provenance,
                         do_plausibility = run_plausibility)

    # git branches
    branch = gh_get_default_branch(r.gh_org_repo)

    println(">>> Update the Default branch from $branch to round$(r.round)?")
    updb = RadioMenu(["yes","no"])
    if request(updb) == 1 # yes
        gh_set_default_branch(r.gh_org_repo, "round$(r.round)")
    else
        println("default branch left at $branch")
    end
    
    println("Where to preprocess this?")
    local_remote = RadioMenu(["local","gh-runner"])
    choice = request(local_remote)
    preprocess_mode = choice == 1 ? "local" : "gh-runner"
    db_update_cell("iterations", "paper_id = '$paperID' AND round = $round", "preprocess_mode", preprocess_mode)
    if choice == 1 # local
        # A fresh clone (not a same-session crash-recovery reuse) may still
        # carry a stale, incomplete replication-package/ from a previous
        # round's commit. Clear it now, right before the genuine re-fetch
        # below, so "already_have_package" can't be satisfied by that stale
        # copy -- see the NOTE above the clone for why this isn't done earlier.
        if !reuse_repo
            stale_package = joinpath(repoloc, "replication-package")
            isdir(stale_package) && rm(stale_package, recursive=true, force=true)
        end

        runner_env = ENV["JULIA_RUNNER_ENV"]
        runner_script = joinpath(repoloc,"runner_precheck.jl")

        # always run the script to fetch/copy the replication package;
        # run_checks only controls whether PackageScanner.precheck_package runs (see write_runner_script)
        cmd = Cmd([
            "julia",
            "--project=$runner_env", "$runner_script"
        ])
        withenv("SHELL" => "/opt/homebrew/bin/fish",
                "GITHUB_WORKSPACE" => "$repoloc",
                "DROPBOX_DOWNLOAD_URL" => replace(link_url, "dl=0" => "dl=1"),
                "PAPER_DOWNLOAD_URL" => replace(paper_link_url, "dl=0" => "dl=1")) do
            res = chomp(read(run(Cmd(cmd)),String))
        end
        if run_checks
            @info "✓ Preprocess complete for paper $paperID round $round"
        else
            @info "✓ Package fetched for paper $paperID round $round — precheck skipped (run_checks=false)"
        end

        # commit all except data
        branch = chomp(read(Cmd(`git rev-parse --abbrev-ref HEAD`,dir = repoloc), String))
        commit_msg = run_checks ? "🚀 prechecks round $(round)" : "📁 setup only (no checks) round $(round)"
        cmd = """
        $(large_file_guard_sh())
        git commit -m '$commit_msg'
        git push origin $branch
        """
        @show gr = read(Cmd(`sh -c $cmd`, dir=repoloc),String)

    else
        # runner
        # set secret on the repo before pushing
        run(`gh secret set DROPBOX_DOWNLOAD_URL --body $(replace(link_url, "dl=0" => "dl=1")) --repo $(r.gh_org_repo)`)
        run(`gh secret set PAPER_DOWNLOAD_URL --body $(replace(paper_link_url, "dl=0" => "dl=1")) --repo $(r.gh_org_repo)`)
    
        branch = chomp(read(Cmd(`git rev-parse --abbrev-ref HEAD`,dir = repoloc), String))
        # The remote workflow must always run so the runner fetches the
        # package and commits the code/docs subset back to the branch --
        # that's independent of whether checks run. run_checks only
        # controls whether runner_precheck.jl's PackageScanner step executes
        # (baked into the script by write_runner_script above); the commit
        # message here must keep the "[trigger remote]" marker in both
        # cases so precheck.yml's `if:` picks up the push. (It must NOT
        # appear in the runner's own result-commit message, or every push
        # would re-trigger the workflow in a loop.)
        commit_msg = run_checks ? "[trigger remote] for round $(round) 🎯" : "[trigger remote] (setup only, no checks) round $(round) 📁"
        cmd = """
        git add .
        git commit -m '$commit_msg'
        git push origin $branch
        """
        run(Cmd(`sh -c $cmd`, dir=repoloc))

        @info "Monitor workflow at: $(r.github_url)/actions"
        if !run_checks
            @info "run_checks=false — the runner will still fetch & commit the package, but PackageScanner precheck will be skipped"
        end
    end

    cd(o) # go back

    # * Delete local repo
    run(`chmod -R u+rwX $repoloc`)
    rm(repoloc, recursive=true, force=true)
end

"""
    large_file_guard_sh(; limit_mb = 95) -> String

Shell snippet that stages the results commit (`git add .` plus
`generated/force-add-files.txt`) while keeping every file larger than
`limit_mb` MiB out of it. GitHub rejects pushes containing a file over
100 MB (GH001), and `.gitignore` only filters by extension, so e.g. Stata
`.mmat` or extension-less simulation output slipped through and failed the
whole push (Rouanet, Barkley, 2026-12-22). Large files go into
`.git/info/exclude` (local to the clone, never committed), anchored to their
path; force-added files over the limit are skipped too. Each excluded path
is echoed as `skipping large file: /path`.

Must be run from the repo root. The same lines live in JPEtemplate's
`precheck.yml` "Commit and push results" step (gh-runner mode) -- keep them in sync.
"""
function large_file_guard_sh(; limit_mb::Integer = 95)
    """
    mkdir -p .git/info
    find . -path ./.git -prune -o -type f -size +$(limit_mb)M -print | sed 's|^\\.||' | tee -a .git/info/exclude | sed 's|^|skipping large file: |'
    git add .
    [ -s generated/force-add-files.txt ] && while IFS= read -r f; do [ -n "\$(find "\$f" -size +$(limit_mb)M 2>/dev/null)" ] && continue; git add -f -- "\$f"; done < generated/force-add-files.txt
    """
end

"""
    preprocess_completed(paperID, round) -> Bool

True iff preprocessing for `paperID` round `round` has actually *finished*,
not just been initiated -- the distinction `preprocess()`'s two modes make
necessary (JPE-Reproducibility/JPE.jl#61):

- `preprocess_mode == "local"`: `preprocess()` runs synchronously, so this
  is trivially `true` by the time it returns.
- `preprocess_mode == "gh-runner"`: `preprocess()` only pushes a
  `[trigger remote]` commit and returns immediately -- the actual fetch +
  Stage A-D run happens later on the self-hosted runner. Same completion
  predicate as `audit_gh_runner_backlog()`: the `replication-package/`
  folder has actually landed on the `roundN` branch.

Returns `false` (not an error) for a missing/unprocessable iteration row or
an unset `preprocess_mode` -- "can't tell" is treated as "not done".
"""
function preprocess_completed(paperID, round)
    iter_df = db_filter_iteration(paperID, round)
    nrow(iter_df) == 1 || return false
    iter = NamedTuple(iter_df[1, :])

    ismissing(iter.preprocess_mode) && return false

    if iter.preprocess_mode == "local"
        return true
    elseif iter.preprocess_mode == "gh-runner"
        ismissing(iter.gh_org_repo) && return false
        return gh_package_exists(iter.gh_org_repo, "round$(round)")
    else
        return false
    end
end


function update_readme(filepath::String, gh_org_repo::String, new_header::String)
    lines = readlines(filepath)
    
    badge_url = "https://github.com/$gh_org_repo/actions/workflows/precheck.yml"
    badge = "[![Run Precheck]($badge_url/badge.svg)]($badge_url)"
    
    # replace first line with new header
    lines[1] = new_header

    # insert the badge and blank lines only if it's not there already.
    if !(lines[3] == badge)
        insert!(lines, 2, "")
        insert!(lines, 3, badge)
    end
    
    # write out new readme.
    open(filepath, "w") do io
        join(io, lines, "\n")
    end

end

"""
    sync_template_files!(repoloc::String)

Overwrite `TEMPLATE.qmd` and `.github/workflows/precheck.yml` in `repoloc`
with the current versions from `JPE-Reproducibility/JPEtemplate` main, via
the GitHub API (so it works the same whether run locally or on the
self-hosted runner, no local JPEtemplate clone required).

Best-effort: a fetch failure (e.g. transient network issue) is warned and
skipped per-file rather than aborting preprocessing, since the fallback is
simply the status quo (whatever version the repo already has).
"""
function sync_template_files!(repoloc::String)
    for relpath in ("TEMPLATE.qmd", joinpath(".github", "workflows", "precheck.yml"))
        try
            content = read(`gh api -H "Accept: application/vnd.github.raw" repos/JPE-Reproducibility/JPEtemplate/contents/$relpath`, String)
            destpath = joinpath(repoloc, relpath)
            mkpath(dirname(destpath))
            write(destpath, content)
            @info "✓ Synced $relpath from JPEtemplate main"
        catch e
            @warn "Could not sync $relpath from JPEtemplate main — leaving existing version in place" exception=e
        end
    end
    sync_gitignore!(repoloc)
end

"""
    sync_gitignore!(repoloc::String)

Merge any `.gitignore` rules from `JPE-Reproducibility/JPEtemplate` main that
this repo's `.gitignore` doesn't already have, appending the missing lines
rather than overwriting the file outright (a paper repo could in principle
have its own legitimate additions). This is what back-fills new exclusion
rules -- e.g. `paper-source/**`, added after some paper repos were already
created from an older template -- into already-existing repos, which
`sync_template_files!`'s other two files don't need (they're always fully
regenerated, never hand-edited per-repo).

Best-effort, same reasoning as `sync_template_files!`: a fetch failure is
warned and skipped rather than aborting preprocessing.
"""
function sync_gitignore!(repoloc::String)
    try
        upstream = read(`gh api -H "Accept: application/vnd.github.raw" repos/JPE-Reproducibility/JPEtemplate/contents/.gitignore`, String)
        destpath = joinpath(repoloc, ".gitignore")
        existing_lines = isfile(destpath) ? Set(readlines(destpath)) : Set{String}()
        missing = [line for line in split(upstream, '\n') if !isempty(strip(line)) && !(line in existing_lines)]
        if !isempty(missing)
            open(destpath, "a") do io
                println(io, "")
                println(io, "# synced from JPEtemplate main (sync_gitignore!)")
                for line in missing
                    println(io, line)
                end
            end
            @info "✓ Appended $(length(missing)) missing .gitignore rule(s) from JPEtemplate main"

            # A new ignore rule only stops *future* untracked files from being
            # added -- it does nothing for paths some earlier round already
            # committed before this rule existed (exactly what happened to
            # paper-source/ on repos created before JPE-Reproducibility/JPE.jl#34
            # added that rule upstream). Untrack any newly-ignored directory
            # pattern that's already tracked, so the next commit actually
            # drops it instead of silently keeping it staged forever.
            for line in missing
                dirname_match = match(r"^([^#!*][^/]*)/\*{0,2}$", line)
                isnothing(dirname_match) && continue
                dir = dirname_match.captures[1]
                try
                    run(Cmd(`git rm -r --cached --ignore-unmatch -q $dir`, dir = repoloc))
                catch e
                    @warn "Could not untrack $dir after gitignore sync" exception=e
                end
            end
        end
    catch e
        @warn "Could not sync .gitignore from JPEtemplate main — leaving existing version in place" exception=e
    end
end

"""
Write the runner_precheck.jl script to the repository location.
This script will be executed by the chosen runner (local or GitHub Actions).

For remote execution the script downloads the replication package via a
plain curl call to a public Dropbox shared link stored in `_variables.yml`.
A local-copy fallback is retained for local preprocessing runs.

If `do_claims` is true, the script also runs Stage C claims extraction
(JPE-Reproducibility/JPE.jl#34) against whatever landed in `paper-source/`
right above: `claims.json` already present means "skip" (no force-rerun from
here -- use `extract_paper_claims(...; force=true)` manually for that); an
ambiguous `.tex` source (multiple candidate roots) means "skip and write
generated/report-claims-extraction.md explaining why" (no interactive
disambiguation is possible in an unattended script -- same reasoning as the
rest of this unattended run); no `.tex` source at all falls back to a PDF
under `paper-source/` (`PackageScanner.find_paper_pdf`/`PackageScanner.extract_pdf_text`),
and only skips if neither a `.tex` nor a `.pdf` source can be found.

If `do_crosscheck` is true, the script also runs Stage D crosscheck
(JPE-Reproducibility/JPE.jl#38) right after Stage A/C, matching claims.json
against Stage A/B's findings. Folded into this same script (rather than a
separate DE-triggered call) so it lands on disk before either runner commits
its results -- `git add .` (here for local mode, or precheck.yml's "Commit
and push results" step for gh-runner mode) picks it up automatically,
matching how Stage C's claims.json already gets committed. Requires
claims.json to exist (i.e. `do_claims` must also be true and have succeeded);
silently does nothing otherwise.

If `do_provenance` is true, the script also runs the raw-data provenance
stage (PackageScanner `run_claude_provenance`) right after the precheck,
against the full unpacked package in the runner workspace (not the
.gitignore-filtered commit) and the precheck's `generated/data-lineage.md`,
plus `claims.json` data sources if Stage C produced them. Writes
`generated/provenance.json` and `generated/report-provenance.md`. `preprocess` turns it on by default
(`preprocess(...; run_provenance = false)` to skip). Always re-runs when enabled (no skip on an
existing `provenance.json`, which would be the previous round's, carried over
on the round branch). Rerun by hand with `run_paper_provenance`.

If `do_plausibility` is true, the script also runs Stage E, the data
plausibility screen (PackageScanner `run_data_plausibility`), after the
provenance stage. It loads every tabular data file of the full unpacked
package, up to `package_max_file_size_gb` per file (larger files are listed
as skipped), and uses `claims.json` for the reported-vs-computed checks if
Stage C produced it. No LLM call. Writes `generated/report-data-plausibility.md`,
which is for the data editor only: it is not included in the compiled
report and is in `REPORTS_NEVER_CAPPED`, so it is never routed to the
author-facing Dropbox large-reports folder. `preprocess` turns it on by
default (`preprocess(...; run_plausibility = false)` to skip).

SECURITY UPGRADE PATH (dormant): to switch to password-protected download,
re-enable the password block in this function and in preprocess(). See
PROPOSAL.md for the full spec.
"""
function write_runner_script(repoloc::String, no_data_scan::Vector{String}; run_checks::Bool = true, do_claims::Bool = false,
                              do_crosscheck::Bool = false, do_provenance::Bool = false,
                              do_plausibility::Bool = false)
    report_capping_helpers_src = read(joinpath(@__DIR__, "report_capping_helpers.jl"), String)
    safe_error_src = read(joinpath(@__DIR__, "safe_error.jl"), String)
    open(joinpath(repoloc, "runner_precheck.jl"), "w") do io
        write(io, """
        using YAML
        using PackageScanner
        using JSON
        using Dates

        $safe_error_src
        function rm_git(extract_dir)
            for (root, dirs, files) in walkdir(extract_dir)
                if ".git" in dirs
                    git_path = joinpath(root, ".git")
                    @info "Removing git repository: \$git_path"
                    rm(git_path, recursive=true, force=true)
                    filter!(d -> d != ".git", dirs)
                    return 0
                end
            end
        end

        # Read configuration
        vars = YAML.load_file(joinpath(ENV["GITHUB_WORKSPACE"], "_variables.yml"))
        @info "Configuration loaded" vars

        dest_path = joinpath(ENV["GITHUB_WORKSPACE"], "replication-package")

        # ── Skip fetch entirely if package is already present locally ─────────
        already_have_package = isdir(dest_path) && !isempty(readdir(dest_path))

        # ── Remote path: download via public Dropbox link ─────────────────────
        url = let u = get(ENV, "DROPBOX_DOWNLOAD_URL", nothing)
            (isnothing(u) || isempty(u)) ? nothing : u
        end

        downloaded_ok = if already_have_package
            @info "Package already present at \$dest_path — skipping download/copy"
            true
        elseif !isnothing(url)
            @info "Downloading package from secret Dropbox link..."
            t0 = time()
            try
                run(`curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors --connect-timeout 30 -C - -o package.zip \$url`)
                @info "Download complete in \$(round(time()-t0, digits=1))s"
                true
            catch e
                @error "curl download failed, will try local fallback" exception=e
                false
            end
        else
            @info "No remote link configured — using local Dropbox path"
            false
        end

        # ── Local fallback: copy from Dropbox Apps folder ─────────────────────
        if !downloaded_ok
            source_path = joinpath(ENV["JPE_DBOX_APPS"], vars["dropbox_rel_path"], "replication-package")
            @info "Copying package from local Dropbox..." source_path
            if !isdir(source_path)
                error("Package not found at \$source_path")
            end
            isdir(dest_path) && rm(dest_path; recursive=true, force=true)
            PackageScanner.mycp(source_path, dest_path; recursive=true, force=true)
            @info "✓ Package copied from local Dropbox"
        end

        # ── Unzip downloaded archive (remote path only) ───────────────────────
        if downloaded_ok && isfile("package.zip")
            @info "Unzipping Dropbox folder archive..."
            tmp_dir = mktempdir()
            try
                run(`unzip -oq package.zip -d \$tmp_dir`)
            catch e
                @warn "unzip exited non-zero (may still be okay)" exception=e
            end
            rm("package.zip"; force=true)

            # Find all ZIPs inside the Dropbox folder
            candidates = filter(readdir(tmp_dir; join=true)) do f
                isfile(f) && endswith(lowercase(f), ".zip")
            end

            isdir(dest_path) && rm(dest_path; recursive=true, force=true)
            mkpath(dest_path)

            if isempty(candidates)
                # No nested ZIP — the author's Dropbox folder contained the
                # replication package's files/subfolders directly (not a .zip),
                # so the extracted tmp_dir already *is* the package.
                @info "No nested ZIP found — using extracted folder contents directly as the package"
                for f in readdir(tmp_dir; join=true)
                    cp(f, joinpath(dest_path, basename(f)); force=true)
                end
                rm_git(dest_path)
            else
                @info "Found \$(length(candidates)) ZIP(s) to extract" candidates

                for pkg_zip in candidates
                    @info "Unzipping \$pkg_zip..."
                    try
                        run(`unzip -oq \$pkg_zip -d \$dest_path`)
                        if isdir(dest_path)
                            rm_git(dest_path)
                        end
                    catch e
                        @warn "unzip of \$pkg_zip exited non-zero" exception=e
                    end
                end
            end

            rm(tmp_dir; recursive=true, force=true)
            @info "✓ Unzip complete"
        end

        if !isdir(dest_path)
            error("Package directory not found at \$dest_path after download/copy step")
        end

        # ── Fetch the paper source (mirrors the replication-package fetch above) ──
        # See JPE-Reproducibility/JPE.jl#34. Fetches whichever folder preprocess()
        # chose (paper_source_subfolder in _variables.yml: paper-author/ if the
        # author uploaded one, #30, else the legacy paper-appendices/) into
        # paper-source/ in the workspace. Best-effort: failures here must not
        # abort the package precheck, which is the primary purpose of this run --
        # Stage C/D consumers just see no paper-source/ and skip accordingly.
        paper_dest_path = joinpath(ENV["GITHUB_WORKSPACE"], "paper-source")
        already_have_paper = isdir(paper_dest_path) && !isempty(readdir(paper_dest_path))

        paper_url = let u = get(ENV, "PAPER_DOWNLOAD_URL", nothing)
            (isnothing(u) || isempty(u)) ? nothing : u
        end

        paper_downloaded_ok = if already_have_paper
            @info "Paper source already present at \$paper_dest_path — skipping download/copy"
            true
        elseif !isnothing(paper_url)
            @info "Downloading paper source from secret Dropbox link..."
            try
                run(`curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors --connect-timeout 30 -C - -o paper.zip \$paper_url`)
                true
            catch e
                @warn "paper source curl download failed, will try local fallback" exception=e
                false
            end
        else
            @info "No remote paper link configured — using local Dropbox path"
            false
        end

        if !paper_downloaded_ok
            try
                paper_source_path = joinpath(ENV["JPE_DBOX_APPS"], vars["paper_source_dropbox_rel_path"], vars["paper_source_subfolder"])
                if isdir(paper_source_path)
                    isdir(paper_dest_path) && rm(paper_dest_path; recursive=true, force=true)
                    mkpath(paper_dest_path)
                    # Unzip any nested archive found directly in the source
                    # folder too (e.g. "Shadi Farahzadi - Paper TEX file.zip")
                    # -- real-world paper-appendices/ folders often have the
                    # actual .tex locked inside one of these rather than
                    # sitting at the top level. Mirrors the remote-download
                    # branch below.
                    for f in readdir(paper_source_path; join=true)
                        if isfile(f) && endswith(lowercase(f), ".zip")
                            @info "Unzipping nested paper-source archive \$f..."
                            try
                                run(`unzip -oq \$f -d \$paper_dest_path`)
                            catch e
                                @warn "unzip of \$f exited non-zero" exception=e
                            end
                        else
                            PackageScanner.mycp(f, joinpath(paper_dest_path, basename(f)); recursive=true, force=true)
                        end
                    end
                    rm_git(paper_dest_path)
                    @info "✓ Paper source copied from local Dropbox"
                else
                    @warn "Paper source not found at \$paper_source_path — skipping (no paper available for Stage C)"
                end
            catch e
                @warn "Could not fetch paper source — skipping (no paper available for Stage C)" exception=e
            end
        elseif isfile("paper.zip")
            @info "Unzipping paper source archive..."
            tmp_dir = mktempdir()
            try
                run(`unzip -oq paper.zip -d \$tmp_dir`)
            catch e
                @warn "unzip of paper source exited non-zero (may still be okay)" exception=e
            end
            rm("paper.zip"; force=true)

            isdir(paper_dest_path) && rm(paper_dest_path; recursive=true, force=true)
            mkpath(paper_dest_path)

            # Find all nested ZIPs inside the extracted Dropbox folder (e.g.
            # the author's "Paper + figs + bib.zip", sometimes alongside a
            # separate journal-office upload) and unzip each of those too --
            # mirrors the replication-package fetch above. Real-world
            # paper-appendices/ folders often have the actual .tex locked
            # inside one of these rather than sitting at the top level.
            nested_zips = filter(readdir(tmp_dir; join=true)) do f
                isfile(f) && endswith(lowercase(f), ".zip")
            end

            for f in readdir(tmp_dir; join=true)
                endswith(lowercase(f), ".zip") || cp(f, joinpath(paper_dest_path, basename(f)); force=true)
            end
            if !isempty(nested_zips)
                @info "Found \$(length(nested_zips)) nested paper-source ZIP(s) to extract" nested_zips
                for z in nested_zips
                    @info "Unzipping \$z..."
                    try
                        run(`unzip -oq \$z -d \$paper_dest_path`)
                    catch e
                        @warn "unzip of \$z exited non-zero" exception=e
                    end
                end
            end

            rm_git(paper_dest_path)
            rm(tmp_dir; recursive=true, force=true)
            @info "✓ Paper source unzip complete"
        end

        # ── Stage C/D: LLM claims extraction + crosscheck (JPE-Reproducibility/JPE.jl#34/#38) ──
        # Claude CLI invocation, prompts, JSON schemas, and coverage scoring
        # all live in PackageScanner.jl now (run_claude_claims_extraction,
        # find_paper_pdf, run_claude_crosscheck, compute_coverage,
        # render_crosscheck_report, read_or_placeholder -- see
        # JPE-Reproducibility/PackageScanner.jl#21 and this repo's #54),
        # called below via the `using PackageScanner` at the top of this
        # generated script. Previously spliced in verbatim as source text
        # from claims_runner_helpers.jl/crosscheck_runner_helpers.jl.

        # Shared helpers spliced in verbatim from report_capping_helpers.jl --
        # used below by the "Cap oversized generated report files" step.
        $(report_capping_helpers_src)

        if $(do_claims)
            claims_dir = joinpath(ENV["GITHUB_WORKSPACE"], "generated")
            mkpath(claims_dir)
            claims_json_path = joinpath(claims_dir, "claims.json")
            claims_report_path = joinpath(claims_dir, "report-claims-extraction.md")

            if isfile(claims_json_path)
                @info "claims.json already exists — skipping Stage C re-extraction"
            elseif !isdir(paper_dest_path) || isempty(readdir(paper_dest_path))
                @warn "no paper source available — skipping Stage C claims extraction"
                open(claims_report_path, "w") do rio
                    println(rio, "# Stage C: Claims Extraction")
                    println(rio, "")
                    println(rio, "**Skipped**: no paper source was available (`paper-source/` empty or missing).")
                end
            else
                tex_result = PackageScanner.extract_latex_text(paper_dest_path)
                if tex_result.ambiguous
                    @warn "ambiguous paper source — multiple candidate main .tex files, skipping Stage C"
                    open(claims_report_path, "w") do rio
                        println(rio, "# Stage C: Claims Extraction")
                        println(rio, "")
                        println(rio, "**Skipped**: ambiguous paper source — multiple candidate main `.tex` files were found, and this unattended run cannot pick one:")
                        println(rio, "")
                        for root in tex_result.roots
                            println(rio, "- `\$root`")
                        end
                        println(rio, "")
                        println(rio, "Resolve manually from a JPE.jl session with `extract_paper_claims(paperID; main_files=[...])`, then re-run preprocess.")
                    end
                else
                    # No .tex root at all -> fall back to a PDF under
                    # paper-source/ (PackageScanner.find_paper_pdf) before
                    # giving up entirely.
                    #
                    # paper_source_round (preprocess()'s find_paper_source_round
                    # fallback -- most papers don't resubmit the paper itself on
                    # a revision round) may differ from this round's own
                    # `round`; note that in the report so it's not mysterious
                    # later why an older paper got used.
                    round_note = let psr = get(vars, "paper_source_round", vars["round"])
                        psr == vars["round"] ? "" : ", from round \$psr"
                    end
                    source_result, source_note = if !isempty(tex_result.roots)
                        tex_result, "LaTeX source (\$(length(tex_result.roots)) root file(s)\$round_note)"
                    else
                        pdf_path = PackageScanner.find_paper_pdf(paper_dest_path)
                        isnothing(pdf_path) ?
                            (nothing, nothing) :
                            (PackageScanner.extract_pdf_text(pdf_path), "PDF fallback (`\$pdf_path`, no .tex source found\$round_note)")
                    end

                    if isnothing(source_result)
                        @warn "no .tex or .pdf source found under paper-source/ — skipping Stage C claims extraction"
                        open(claims_report_path, "w") do rio
                            println(rio, "# Stage C: Claims Extraction")
                            println(rio, "")
                            println(rio, "**Skipped**: no `.tex` or `.pdf` source found under `paper-source/`.")
                        end
                    else
                        flattened_path = joinpath(paper_dest_path, "_flattened.tex")
                        write(flattened_path, source_result.text)
                        try
                            extraction = PackageScanner.run_claude_claims_extraction(flattened_path)
                            open(claims_json_path, "w") do jio
                                JSON.print(jio, extraction.claims, 2)
                            end
                            open(claims_report_path, "w") do rio
                                println(rio, "# Stage C: Claims Extraction")
                                println(rio, "")
                                println(rio, "**Done** (\$(Dates.now())), via \$source_note. Extraction cost: \\\$\$(extraction.cost_usd)")
                            end
                            @info "✓ Stage C claims extraction complete, cost \\\$\$(extraction.cost_usd)"
                        catch e
                            @warn "Stage C claims extraction failed: \$(safe_error_summary(e))"
                            open(claims_report_path, "w") do rio
                                println(rio, "# Stage C: Claims Extraction")
                                println(rio, "")
                                println(rio, "**Failed**: \$(safe_error_summary(e))")
                            end
                        finally
                            rm(flattened_path, force=true)
                        end
                    end
                end
            end
        end

        # ── PackageScanner precheck ────────────────────────────────────────────
        if $(run_checks)
            pkg_size     = vars["package_size_gb"]
            max_pkg_size = vars["package_max_pkg_size_gb"]
            max_file_size = vars["package_max_file_size_gb"]

            if pkg_size > max_pkg_size
                @info "Package >\$(max_pkg_size) GB — using partial extraction mode"
                pkg_dir, manifest = PackageScanner.prepare_package_for_precheck(
                    dest_path, size_threshold_gb=max_file_size, interactive=false)
                PackageScanner.precheck_package(pkg_dir, pre_manifest=manifest,
                                                no_data_scan=$(no_data_scan))
                precheck_dir = pkg_dir
            else
                @info "Unzipping files in \$dest_path"
                try
                    zips = PackageScanner.read_and_unzip_directory(dest_path)
                    @info "Unzipped \$(length(zips)) file(s)"
                catch e
                    @warn "Unzip had issues (may be okay)" exception=e
                end
                @info "Running precheck on \$dest_path"
                PackageScanner.precheck_package(dest_path, no_data_scan=$(no_data_scan))
                @info "✓ Precheck complete"
                precheck_dir = dest_path
            end

            # ── Force-track classified code files even under `data/` dirs ─────
            # JPEtemplate's .gitignore excludes **/data/*, which can hide
            # genuine author code (already flagged as code by classify_files)
            # from git. List those paths, relative to the repo root, so a
            # later `git add -f` step can force-track them.
            program_files_txt = joinpath(ENV["GITHUB_WORKSPACE"], "generated", "program-files.txt")
            if isfile(program_files_txt)
                force_add_exclude = vcat($(no_data_scan), ["__pycache__"])
                rels = String[]
                for line in eachline(program_files_txt)
                    isempty(strip(line)) && continue
                    if !any(occursin(pat, line) for pat in force_add_exclude)
                        # These files have never been committed before (that's
                        # the whole reason they need force-adding), so their
                        # content has never passed through a secret check.
                        # Redact in place before it's staged -- same
                        # SECRET_PATTERNS the secrets report already scanned
                        # this content with, so a redaction here always agrees
                        # with what report-secrets.md flagged.
                        try
                            original = read(line, String)
                            redacted = PackageScanner.redact_secrets(original)
                            if redacted != original
                                write(line, redacted)
                                @warn "Redacted possible secret(s) in \$line before force-adding to git"
                            end
                        catch e
                            @warn "Could not check \$line for secrets before force-add — leaving as-is" exception=e
                        end
                        push!(rels, relpath(line, ENV["GITHUB_WORKSPACE"]))
                    end
                end
                open(joinpath(ENV["GITHUB_WORKSPACE"], "generated", "force-add-files.txt"), "w") do fio
                    for rel in rels
                        println(fio, rel)
                    end
                end
                @info "✓ Wrote \$(length(rels)) path(s) to generated/force-add-files.txt"
            end

            # ── Raw-data provenance (PackageScanner provenance.jl) ─────────────
            # Runs on the full unpacked package (precheck_dir, data files
            # included -- the commit below is .gitignore-filtered) using the
            # precheck's data-lineage.md and Stage C's claims.json data
            # sources if present. On by default; preprocess(...; run_provenance=false) skips it.
            if $(do_provenance)
                gen_dir = joinpath(ENV["GITHUB_WORKSPACE"], "generated")
                provenance_json_path = joinpath(gen_dir, "provenance.json")
                provenance_report_path = joinpath(gen_dir, "report-provenance.md")
                # No "already exists" skip: a round-N branch starts from round
                # N-1's, so an existing provenance.json is the previous round's
                # verdict on a package that has since been revised.
                begin
                    # precheck_package writes to <precheck_dir>/../generated, which in
                    # partial-extraction mode is not the workspace generated/.
                    lineage_src = normpath(joinpath(precheck_dir, "..", "generated", "data-lineage.md"))
                    lineage_dst = joinpath(gen_dir, "data-lineage.md")
                    if isfile(lineage_src) && lineage_src != normpath(lineage_dst)
                        cp(lineage_src, lineage_dst; force=true)
                    end
                    try
                        prov = PackageScanner.run_claude_provenance(precheck_dir, gen_dir)
                        open(provenance_json_path, "w") do jio
                            JSON.print(jio, prov.result, 2)
                        end
                        write(provenance_report_path, PackageScanner.render_provenance_report(prov.result))
                        @info "✓ Provenance stage complete, cost \\\$\$(prov.cost_usd)"
                    catch e
                        @warn "Provenance stage failed: \$(safe_error_summary(e))"
                        open(provenance_report_path, "w") do rio
                            println(rio, "### Raw-Data Provenance")
                            println(rio, "")
                            println(rio, "**Failed**: \$(safe_error_summary(e))")
                        end
                    end
                end
            end

            # ── Stage E: data plausibility (PackageScanner data_plausibility.jl) ──
            # Full unpacked package (precheck_dir), arithmetic only, no LLM.
            # The report is for the data editor: kept out of the compiled
            # report and never capped/routed to the author-facing Dropbox
            # folder (REPORTS_NEVER_CAPPED). Runs before the capping step below.
            if $(do_plausibility)
                gen_dir = joinpath(ENV["GITHUB_WORKSPACE"], "generated")
                plausibility_report_path = joinpath(gen_dir, "report-data-plausibility.md")
                try
                    t0 = time()
                    res = PackageScanner.run_data_plausibility(precheck_dir, gen_dir;
                        claims_path = joinpath(gen_dir, "claims.json"),
                        no_data_scan = $(no_data_scan),
                        max_file_gb = vars["package_max_file_size_gb"])
                    @info "✓ Stage E data plausibility complete: \$(length(res)) file(s) in \$(round(time() - t0, digits = 1)) s"
                catch e
                    @warn "Stage E data plausibility failed: \$(safe_error_summary(e))"
                    open(plausibility_report_path, "w") do rio
                        println(rio, "### Data Plausibility / Forensic-Statistics Audit")
                        println(rio, "")
                        println(rio, "**Failed**: \$(safe_error_summary(e))")
                    end
                end
            end

            # ── Stage D: claims-vs-package crosscheck (JPE-Reproducibility/JPE.jl#38) ──
            # Must run here, before the "cap oversized reports" step below --
            # that step replaces a large report-data-dependencies.md with a
            # short placeholder + Dropbox link, which would starve this of
            # its main evidence source. Requires claims.json (Stage C, above)
            # to already exist -- silently skipped otherwise (e.g. Stage C
            # was disabled, or found no usable paper source).
            if $(do_crosscheck)
                gen_dir = joinpath(ENV["GITHUB_WORKSPACE"], "generated")
                crosscheck_claims_path = joinpath(gen_dir, "claims.json")
                crosscheck_json_path = joinpath(gen_dir, "crosscheck.json")
                crosscheck_report_path = joinpath(gen_dir, "report-crosscheck.md")

                if !isfile(crosscheck_claims_path)
                    @info "no claims.json — skipping Stage D crosscheck"
                elseif isfile(crosscheck_json_path)
                    @info "crosscheck.json already exists — skipping Stage D re-run"
                else
                    bundle_dir = mktempdir()
                    try
                        cp(crosscheck_claims_path, joinpath(bundle_dir, "claims.json"))
                        write(joinpath(bundle_dir, "data_dependencies.md"),
                              PackageScanner.read_or_placeholder(joinpath(gen_dir, "report-data-dependencies.md"), "(not available)"))
                        write(joinpath(bundle_dir, "code_manifest.txt"),
                              PackageScanner.read_or_placeholder(joinpath(gen_dir, "program-files-manifest.csv"),
                                                   PackageScanner.read_or_placeholder(joinpath(gen_dir, "program-files.txt"), "(not available)")))
                        write(joinpath(bundle_dir, "data_manifest.txt"),
                              PackageScanner.read_or_placeholder(joinpath(gen_dir, "data-files-manifest.csv"), "(not available)"))

                        extraction = PackageScanner.run_claude_crosscheck(bundle_dir)
                        verdicts = extraction.result["verdicts"]
                        orphan_code_files = extraction.result["orphan_code_files"]
                        coverage = PackageScanner.compute_coverage(verdicts)

                        open(crosscheck_json_path, "w") do jio
                            JSON.print(jio, Dict("verdicts" => verdicts, "coverage" => coverage,
                                                  "orphan_code_files" => orphan_code_files), 2)
                        end
                        write(crosscheck_report_path, PackageScanner.render_crosscheck_report(verdicts, coverage, orphan_code_files))
                        @info "✓ Stage D crosscheck complete, cost \\\$\$(extraction.cost_usd), overall coverage \$(coverage["overall"])%"
                    catch e
                        @warn "Stage D crosscheck failed: \$(safe_error_summary(e))"
                        open(crosscheck_report_path, "w") do rio
                            println(rio, "### Paper vs. Code/Data Crosscheck")
                            println(rio, "")
                            println(rio, "**Failed**: \$(safe_error_summary(e))")
                        end
                    finally
                        rm(bundle_dir, recursive=true, force=true)
                    end
                end
            end

            # ── Cap oversized generated report files & route appendices ────────
            # A full copy goes to a permanent Dropbox link (see large_reports_url
            # in _variables.yml) instead of a GitHub Actions artifact: paper repos
            # are private and authors never get repo access, so an artifact link
            # would be unreachable to them -- and artifacts expire after 90 days
            # regardless. The Dropbox folder link does not expire.
            #
            # cap_and_route_reports! (spliced in above from
            # report_capping_helpers.jl) always routes *-appendix.md files
            # (PackageScanner.jl's own main+appendix convention, e.g.
            # report-pii.md / report-pii-appendix.md) regardless of size, and
            # truncates any other report-*.md file over DEFAULT_REPORT_MAX_LINES
            # -- so no overflow content from generated/ ever ends up embedded in
            # the compiled report.
            let gen_dir = joinpath(ENV["GITHUB_WORKSPACE"], "generated")
                reports_url = get(vars, "large_reports_url", nothing)
                if isdir(gen_dir) && !isnothing(reports_url) && haskey(ENV, "JPE_DBOX_APPS")
                    reports_dest = joinpath(ENV["JPE_DBOX_APPS"], vars["dropbox_rel_path"], "large-reports")
                    routed = cap_and_route_reports!(gen_dir, reports_dest, reports_url)
                    isempty(routed) || @info "Routed to Dropbox large-reports/: \$(join(routed, ", "))"
                end
            end
        else
            @info "run_checks=false — package fetched, skipping PackageScanner precheck"
        end
        """)
    end
    @info "Created runner_precheck.jl at $repoloc"
end


"""
    revoke_preprocessing_link(paperID, round)

Revoke the public Dropbox shared link that was created during `preprocess()`.
Call this after remote preprocessing finishes successfully to close the link.
"""
function revoke_preprocessing_link(paperID, round)
    rt = db_filter_iteration(paperID, round)
    if nrow(rt) != 1
        error("No iteration found for $paperID round $round")
    end
    r = rt[1, :]

    # Retrieve link id from the cloned repo's _variables.yml
    # (we re-use the local temp clone path convention from preprocess)
    d = tempdir()
    repoloc = joinpath(d, string(paperID, "-", round))

    vars_path = joinpath(repoloc, "_variables.yml")
    if !isfile(vars_path)
        # Try to clone it fresh
        gh_clone_branch(r.gh_org_repo, "round$(round)", to=repoloc)
        vars_path = joinpath(repoloc, "_variables.yml")
    end

    if !isfile(vars_path)
        @warn "Could not find _variables.yml — cannot revoke link automatically"
        return
    end

    # Parse the download URL from _variables.yml (strip ?dl=1 for revocation)
    link_url = nothing
    for line in eachline(vars_path)
        m = match(r"^dropbox_download_url:\s*\"?(.+?)\"?\s*$", line)
        if !isnothing(m)
            link_url = replace(m.captures[1], r"\?dl=\d$" => "")
            break
        end
    end

    if isnothing(link_url) || isempty(link_url)
        @warn "No dropbox_download_url in _variables.yml for $paperID R$round"
        return
    end

    @info "Revoking Dropbox shared link for $paperID R$round..."
    dbox_revoke_link(link_url, dbox_token)
    @info "✓ Link revoked"
end