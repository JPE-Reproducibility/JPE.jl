

const GH_EXPECTED_USER = "jpedataeditor"

"""
    gh_check_auth()

Verify that the `gh` CLI is authenticated as `$GH_EXPECTED_USER`.
Issues a `@warn` if a different account is active (wrong account means all
GitHub operations go to the wrong org). Called automatically from `__init__`.
"""
function gh_check_auth()
    try
        login = chomp(read(`gh api user --jq '.login'`, String))
        if login != GH_EXPECTED_USER
            @warn "gh CLI is authenticated as '$login', expected '$GH_EXPECTED_USER'. GitHub operations may go to the wrong account."
        else
            @info "gh auth ok: $login"
        end
    catch e
        @warn "Could not verify gh CLI authentication: $e"
    end
end

"""
    gh_get_default_branch(gh_org_repo::String) -> String

Return the current default branch of `gh_org_repo` (format `"owner/repo"`).
"""
function gh_get_default_branch(gh_org_repo::String)::String
    chomp(read(`gh api repos/$gh_org_repo --jq '.default_branch'`, String))
end

"""
    gh_set_default_branch(gh_org_repo::String, branch::String)

Set the default branch of `gh_org_repo` (format `"owner/repo"`) to `branch`.
Returns `true` on success, `false` on failure (via `gh_silent_run`).
"""
function gh_set_default_branch(gh_org_repo::String, branch::String)
    gh_silent_run(`gh api -X PATCH repos/$gh_org_repo -f default_branch=$branch`)
end

gh_delete_repo(url) = run(`gh repo delete $url --yes`)
gh_create_repo(gh_org_repo) = run(`gh repo create $(gh_org_repo) --private --template JPE-Reproducibility/JPEtemplate`)

function gh_pull(paper_id; round=nothing)
    paper = db_filter_paper(paper_id)
    if nrow(paper) != 1
        error("Paper ID $paperID not found or has multiple entries")
    end

    r = NamedTuple(paper[1, :])
    use_round = isnothing(round) ? r.round : round

    # Set up paths
    localloc = get_dbox_loc(r.journal, r.paper_slug, use_round, full = true)
    repo_path = joinpath(localloc, "repo")

    # Handle repository - check if it exists first
    if isdir(repo_path)
        @info "Repository already exists at $repo_path"
        # Pull latest changes instead of cloning
        try
            run(Cmd(`git pull`, dir=repo_path))
            @info "Pulled latest changes from remote repository"
        catch e
            @warn "Could not pull latest changes: $e"
            @info "You may need to commit your local changes first"
        end
    else
        # Clone if it doesn't exist
        gh_clone_branch(r.gh_org_repo, "round$(use_round)", to = repo_path)
        @info "Cloned repository to $repo_path"
    end
    return (r,repo_path)
end

"""
    gh_commit_and_push_generated!(repo_path::String, message::String) -> Bool

Stage, commit, and push every change under `repo_path`'s `generated/`
folder -- used after `review_paper_readme`/`build_replicator_checklist`
(Stage R, the replicator checklist), neither of which auto-commits/pushes
itself (by design: a human reviews a report before it goes anywhere). By
the time this is called, that review has already happened; the only
remaining failure mode is simply forgetting to push, which would leave the
GitHub link sent to the replicator pointing at nothing. Scoped to
`generated/` only, not `git add -A`, so it never sweeps up unrelated
changes elsewhere in the repo.

Returns `true` if something was actually committed and pushed, `false` if
there was nothing new under `generated/` (not an error -- e.g. re-running
`assign_replicators` after everything was already pushed).
"""
function gh_commit_and_push_generated!(repo_path::String, message::String)
    run(Cmd(`git add generated/`, dir = repo_path))
    nothing_staged = success(Cmd(`git diff --cached --quiet`, dir = repo_path))
    if nothing_staged
        @info "nothing new under generated/ to commit at $repo_path"
        return false
    end
    run(Cmd(`git commit -m $message`, dir = repo_path))
    run(Cmd(`git push`, dir = repo_path))
    return true
end

function gh_rename_branch(gh_url::String, old::String, new::String)
    cmd = Cmd([
        "gh", "api",
        "-X", "POST",
        "repos/$gh_url/branches/$old/rename",
        "-f", "new_name=$new"
    ])
    gh_silent_run(cmd)
end

function gh_clone_branch(gh_url,round;to = nothing)
    if isnothing(to)
        run(`git clone --branch $(round) --single-branch git@github.com:$(gh_url)`)
    else
        if isdir(to)
            @warn "directory $to already exists - removing"
            rm(to, recursive=true, force=true)
        end
        run(`git clone --branch $(round) --single-branch git@github.com:$(gh_url) $to`)
    end
end

function gh_create_branch_on_github_from(gh_url,from,to)
    
    # Check if `to` branch already exists
    try
        read(`gh api repos/$(gh_url)/git/ref/heads/$(to)`, String)
        @warn "Branch $(to) already exists, skipping creation"
        return
    catch
        # Branch doesn't exist, proceed with creation
    end
    
    # Get the latest commit SHA of version1
    sha=strip(read(`gh api repos/$(gh_url)/git/ref/heads/$(from) --jq .object.sha`, String))

    # Create `to` from `from`
    cmd = Cmd([
        "gh", "api",
        "-X", "POST",
        "repos/$(gh_url)/git/refs",
        "-f", "ref=refs/heads/$(to)",
        "-f", "sha=$(sha)"
    ])
    gh_silent_run(cmd)
end

"""
    gh_package_exists(gh_org_repo::String, branch::String) -> Bool

Check whether `replication-package/` exists at the root of `branch` in `gh_org_repo`.
Used to detect gh-runner dispatches whose precheck workflow never ran (e.g. the
self-hosted runner was offline), so the package never got downloaded and committed.
"""
function gh_package_exists(gh_org_repo::String, branch::String)::Bool
    try
        # stderr silenced: a 404 here is the expected "not done yet" answer,
        # not an error worth printing (it used to spam `gh: Not Found (HTTP 404)`)
        read(pipeline(`gh api repos/$gh_org_repo/contents/replication-package\?ref=$branch --jq .\[0\].name`; stderr=devnull), String)
        true
    catch
        false
    end
end

"""
    gh_last_run_status(gh_org_repo::String, branch::String) -> String

Status of the most recent GitHub Actions run on `branch` of `gh_org_repo`
(e.g. "completed", "queued", "in_progress"), or "none"/"unknown".
A run stuck on "queued" for a long time indicates the self-hosted runner is offline.
"""
function gh_last_run_status(gh_org_repo::String, branch::String)::String
    gh_last_run_info(gh_org_repo, branch).status
end

"""
    gh_last_run_info(gh_org_repo::String, branch::String) -> NamedTuple

`(status, created_at)` of the most recent GitHub Actions run on `branch`.
`status` as in [`gh_last_run_status`](@ref); `created_at` is a UTC `DateTime`,
or `nothing` when there is no run or the lookup failed.
"""
function gh_last_run_info(gh_org_repo::String, branch::String)
    try
        out = chomp(read(pipeline(`gh run list --repo $gh_org_repo --branch $branch --limit 1 --json status,createdAt --jq '.[0] // empty | [.status, .createdAt] | join(" ")'`; stderr=devnull), String))
        parse_gh_run_info(out)
    catch
        (status = "unknown", created_at = nothing)
    end
end

"""
    parse_gh_run_info(out::AbstractString) -> NamedTuple

Parse `"<status> <createdAt>"` as printed by [`gh_last_run_info`](@ref)'s jq
filter (e.g. `"queued 2026-12-21T09:18:22Z"`). Empty output (no runs) gives
`status = "none"`.
"""
function parse_gh_run_info(out::AbstractString)
    parts = split(strip(out))
    (isempty(parts) || parts[1] == "null") && return (status = "none", created_at = nothing)
    created = length(parts) >= 2 ? tryparse(DateTime, rstrip(parts[2], 'Z'), dateformat"yyyy-mm-ddTHH:MM:SS") : nothing
    (status = String(parts[1]), created_at = created)
end

"""
    gh_runner_pending_message(label, status, created_at; runner_busy = false, now = now(UTC), stale = Hour(1)) -> (Symbol, String)

Log level and message for a gh-runner dispatch whose package has not landed
yet. A run still `queued` for longer than `stale` while no other dispatch is
`in_progress` (`runner_busy = false`) almost always means the self-hosted
runner is down (see `ssh unito`, `launchctl kickstart`): `:warn`. With
`runner_busy = true` the single runner is alive and working through the
queue, so a long wait is `:info`. `created_at` is when the run was created
(a rerun keeps it), hence the need for `runner_busy`.
A recently queued or running job is `:info`. A completed run without the
package on the branch (e.g. the results push failed) or an unknown status is
`:warn`.
"""
function gh_runner_pending_message(label::AbstractString, status::AbstractString, created_at;
                                   runner_busy::Bool = false,
                                   now::DateTime = Dates.now(UTC), stale::Period = Hour(1))
    age = created_at === nothing ? nothing : now - created_at
    agestr = age === nothing ? "" : " (created $(round(Dates.value(age) / 3_600_000; digits = 1))h ago)"
    if status == "queued" && runner_busy
        return (:info, "$label: precheck run queued$agestr -- waiting for the runner (busy with another paper)")
    elseif status == "queued" && age !== nothing && age > stale
        return (:warn, "$label: precheck run queued$agestr -- self-hosted runner offline?")
    elseif status in ("queued", "in_progress", "waiting", "pending")
        return (:info, "$label: precheck run $status$agestr")
    elseif status == "completed"
        return (:warn, "$label: last precheck run completed but replication-package/ is not on the branch -- check the run (failed push?)")
    else
        return (:warn, "$label: no package on branch, last run status '$status'")
    end
end


function gh_repo_exists(repo::String)::Bool
    try
        read(`gh api repos/$repo --jq .id`, String)
        return true
    catch e
        return false
    end
end




function gh_delete_branch(owner_repo::String, branch::String)
    cmd = Cmd([
        "gh", "api",
        "-X", "DELETE",
        "repos/$owner_repo/git/refs/heads/$branch"
    ])
    run(cmd)  # or you can capture output with read(cmd, String) if you want
end


function wait_for_branch(gh_url::String, branch::String; max_wait=10, interval=1)
    for i in 1:max_wait
        try
            sha = strip(read(`gh api repos/$gh_url/git/ref/heads/$branch --jq .object.sha`, String))
            println("✅ Branch '$branch' is now available. SHA: $sha")
            return sha
        catch e
            @info "waiting for $branch to appear $i"
            sleep(interval)
        end
    end
    error("❌ Timed out waiting for branch '$branch' in repo '$gh_url'")
end


function gh_silent_run(cmd::Cmd)
    try
        run(pipeline(cmd, stdout=devnull, stderr=devnull))
        return true
    catch e
        @warn "Command failed" command=cmd error=e
        return false
    end
end

"""
    gh_remove_org_member(username::AbstractString; org::String = "JPE-Reproducibility")

Removes `username` from the GitHub organization `org` via
`gh api -X DELETE orgs/{org}/members/{username}`. Returns `true` on success,
`false` otherwise (e.g. the user was already not a member).
"""
function gh_remove_org_member(username::AbstractString; org::String = "JPE-Reproducibility")
    gh_silent_run(`gh api -X DELETE orgs/$org/members/$username`)
end


function force_git_clone(repo_url::String, local_path::String)
    # Remove existing directory if it exists
    if isdir(local_path)
        println("Removing existing directory: $local_path")
        rm(local_path, recursive=true, force=true)
    end
    
    # Clone fresh
    println("Cloning $repo_url to $local_path")
    run(`git clone $repo_url $local_path`)
    
    return local_path
end

"""
    sanitize_repo_name(name::AbstractString; interactive::Bool=true)

Convert a personal name into a GitHub-safe ASCII repository name.
Includes extensive transliteration rules and a final fallback that
prompts the user for unknown characters if `interactive=true`.
"""
function sanitize_repo_name(name::AbstractString; interactive::Bool=true)
    translit_map = Dict(
        # Scandinavian & German
        'ä'=>"ae",'ö'=>"oe",'ü'=>"ue",'Ä'=>"Ae",'Ö'=>"Oe",'Ü'=>"Ue",'ß'=>"ss",
        'å'=>"aa",'Å'=>"Aa",'æ'=>"ae",'Æ'=>"Ae",'ø'=>"oe",'Ø'=>"Oe",

        # Spanish
        'á'=>"a",'é'=>"e",'í'=>"i",'ó'=>"o",'ú'=>"u",'ñ'=>"n",
        'Á'=>"a",'É'=>"e",'Í'=>"i",'Ó'=>"o",'Ú'=>"u",'Ñ'=>"n",

        # French / Portuguese
        'ç'=>"c",'Ç'=>"C",'à'=>"a",'À'=>"a",'è'=>"e",'È'=>"e",'ù'=>"u",'Ù'=>"u",
        'â'=>"a",'Â'=>"a",'ê'=>"e",'Ê'=>"e",'î'=>"i",'Î'=>"i",'ô'=>"o",'Ô'=>"o",
        'û'=>"u",'Û'=>"u",'ë'=>"e",'Ë'=>"e",'ï'=>"i",'Ï'=>"i",'ÿ'=>"y",'Ÿ'=>"y",

        # Italian
        'ò'=>"o",'Ò'=>"o",'ì'=>"i",'Ì'=>"i",'ù'=>"u",'Ù'=>"u",

        # Polish
        'ą'=>"a",'Ą'=>"a",'ć'=>"c",'Ć'=>"c",'ę'=>"e",'Ę'=>"e",'ł'=>"l",'Ł'=>"l",
        'ń'=>"n",'Ń'=>"n",'ś'=>"s",'Ś'=>"s",'ź'=>"z",'Ź'=>"z",'ż'=>"z",'Ż'=>"z",

        # Czech / Slovak
        'č'=>"c",'Č'=>"c",'ď'=>"d",'Ď'=>"d",'ě'=>"e",'Ě'=>"e",'ň'=>"n",'Ň'=>"n",
        'ř'=>"r",'Ř'=>"r",'š'=>"s",'Š'=>"s",'ť'=>"t",'Ť'=>"t",'ž'=>"z",'Ž'=>"z",

        # Hungarian
        'ő'=>"o",'Ő'=>"o",'ű'=>"u",'Ű'=>"u",

        # Romanian
        'ă'=>"a",'Ă'=>"a",'ș'=>"s",'Ș'=>"s",'ş'=>"s",'ţ'=>"t",'ț'=>"t",
        'Ț'=>"t",'Ţ'=>"t",

        # Baltic
        'ā'=>"a",'Ā'=>"a",'č'=>"c",'Č'=>"c",'ē'=>"e",'Ē'=>"e",'ģ'=>"g",'Ģ'=>"g",
        'ī'=>"i",'Ī'=>"i",'ķ'=>"k",'Ķ'=>"k",'ļ'=>"l",'Ļ'=>"l",'ņ'=>"n",'Ņ'=>"n",
        'ū'=>"u",'Ū'=>"u",

        # Balkan (Croatian/Serbian/Slovenian/Albanian variants)
        'đ'=>"d",'Đ'=>"d",'ć'=>"c",'Ć'=>"c",'š'=>"s",'Š'=>"s",'ž'=>"z",'Ž'=>"z"
    )

    # Step 1 — explicit transliteration
    buf = IOBuffer()
    unknown_chars = Char[]

    for c in name
        if haskey(translit_map, c)
            print(buf, translit_map[c])
        elseif c in 'A':'Z' || c in 'a':'z' || c in '0':'9' || isspace(c) ||
               c in ('-', '_', '.', '\'')
            print(buf, c)
        else
            push!(unknown_chars, c)
        end
    end

    # Step 2 — fallback for unknown chars:
    if !isempty(unknown_chars)
        # Try Unicode NFD decomposition and strip diacritics
        decomposed = Unicode.normalize(name, :NFD)
        stripped = replace(decomposed, r"\p{Mn}" => "")  # remove marks

        # After stripping, check if any unexpected chars remain
        still_bad = filter(c -> !(c in 'A':'Z' || c in 'a':'z' ||
                                  c in '0':'9' || isspace(c) ||
                                  c in ('-', '_', '.', '\'')), stripped)

        if !isempty(still_bad) && interactive
            println("Unrecognized characters found: ", still_bad)
            println("Enter a plain ASCII replacement for each character.")
            repl = Dict{Char,String}()
            for c in still_bad
                print("Replacement for '$c': ")
                repl[c] = readline()
            end
            # Apply the mapping
            for (c, r) in repl
                stripped = replace(stripped, string(c) => r)
            end
        end

        write(buf, stripped)
    end

    s = String(take!(buf))

    # Step 3 — whitespace → hyphens
    s = replace(s, r"\s+" => "-")

    # Step 4 — keep only allowed [a-z0-9._-]
    s = replace(lowercase(s), r"[^a-z0-9._-]" => "")

    # Step 5 — collapse hyphens and trim
    s = replace(s, r"-+" => "-")
    s = strip(s, '-')

    return titlecase(s)
end
