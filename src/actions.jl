

"""
display list of cases which require DE's attention

Three DE-owned queues, distinguishable by `:status` in the result:
`"author_back_de"` (awaiting a `preprocess_pending()` decision),
`"preprocessed"` (ready for `dispatch()`), and `"replicator_back_de"`
(awaiting `de_process_waiting_reports()`).
"""
function de_waiting()
    p = db_filter_status("author_back_de","preprocessed","replicator_back_de")
    select(p,:paper_id,:paper_slug,:round,:surname_of_author, :status)
end

"""
prepare a draft reminder email for every paper with status `with_author`
that has been waiting more than `n` days (default 100)
"""
function send_late(n::Integer = 100)
    p = db_filter_status_duration(n)

    for r in eachrow(p)
        days = Dates.value(Dates.today() - r.date_with_authors)
        gmail_late_author(r.firstname_of_author, r.paper_id, r.title, days, r.email_of_author,
            email2 = ismissing(r.email_of_second_author) ? nothing : r.email_of_second_author)
        println("drafted late reminder for $(r.paper_slug) ($days days)")
    end
    return p
end

function de_process_waiting_reports()
    p = db_filter_status("replicator_back_de")

    for r in eachrow(p)
        println("process $(r.paper_slug)?")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option (Yes)
        if request(yes_no_menu) == 1 
            # print summary of latest iteration to screen
            report_latest_iteration(r.paper_id)
            # pull report
            write_report(r.paper_id)
            println()
            println("👉 Ready to take a decision?")
            yes_no_menu = RadioMenu(["No", "Yes"])  # Default is first option (No)
            if request(yes_no_menu) == 2 
                println()
                println("Accept or Revise and Resubmit?")
                accept_or_reject = RadioMenu(["Accept", "Revise"])  # Default is first option (Accept)
                if request(accept_or_reject) == 1
                    de_make_decision(r.paper_id,"accept")
                    @info "$(r.paper_id) successfully accepted"

                else
                    de_make_decision(r.paper_id,"revise")
                    @info "processed $(r.paper_id) successfully"
                    @info "DRAFT email ready, need to send now!"
                end
            else
                @info "no decision for $(r.paper_id) taken"
                return
            end
        else
            continue    
        end
    end

    @info "updating workloads"
    replicator_workload_report(update_gsheet=true)

    @info "updating replicator assignments on gsheet"
    replicator_assignments( )

    @info "creating backup"
    db_bk_create()

end


"""
    mark_preprocessed!(paperID, round)

Transition `paperID` from `"author_back_de"` to `"preprocessed"`, setting
`iterations.date_preprocessed`. Guarded by `update_paper_status`'s own
`from_status` check, so calling this on a paper that isn't currently
`"author_back_de"` errors instead of silently double-transitioning.
"""
function mark_preprocessed!(paperID, round)
    update_paper_status(paperID, "author_back_de", "preprocessed") do con
        DBInterface.execute(con, """
        UPDATE iterations
        SET date_preprocessed = ?
        WHERE paper_id = ? AND round = ?
        """, (today(), paperID, round))
    end
end

"""
    preprocess_pending(; kwargs...)

Decoupled from `dispatch()`/`assign()` (JPE-Reproducibility/JPE.jl#61): walk
every paper with status `"author_back_de"` and interactively offer to
`preprocess()` it, exactly like `dispatch()` used to do inline -- just
without also deciding a replicator in the same breath. Run this whenever
(e.g. daily, alongside `monitor_file_requests()`), independently of when
you later decide who to assign.

For `preprocess_mode == "local"`, `preprocess()` returning means done, so
status is bumped to `"preprocessed"` immediately. For `"gh-runner"` mode,
`preprocess()` only triggers the remote run -- those rows deliberately stay
`"author_back_de"` here; `reconcile_gh_runner_preprocessing()` picks up
their completion later. `kwargs` are passed straight through to
`preprocess()` (e.g. `run_checks`, `max_pkg_size_gb`).
"""
function preprocess_pending(; kwargs...)
    rows = db_filter_status("author_back_de")

    for r in eachrow(rows)
        cid = case_id(r.journal,r.surname_of_author,r.paper_id,r.round)
        dbox_path_full = get_dbox_loc(r.journal, r.paper_slug, r.round, full = false)
        size_gb = dbox_get_folder_size(joinpath(dbox_path_full, "replication-package"))
        println("preprocess $cid ($size_gb GB) ?")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option
        if request(yes_no_menu) == 1
            preprocess(r.paper_id; kwargs...)

            if preprocess_completed(r.paper_id, r.round)
                mark_preprocessed!(r.paper_id, r.round)
                @info "✓ $cid preprocessed"
            else
                @info "⏳ $cid dispatched to gh-runner -- will move to 'preprocessed' once the workflow completes (see reconcile_gh_runner_preprocessing())"
            end
        else
            println("skipping $cid")
        end
    end
end

"""
    reconcile_gh_runner_preprocessing()

For every `"author_back_de"` paper whose current round was sent to
gh-runner by `preprocess_pending()` (`iterations.preprocess_mode ==
"gh-runner"`, not yet confirmed done), check `preprocess_completed()` and,
if true, call `mark_preprocessed!`. Run periodically -- e.g. alongside
`audit_gh_runner_backlog()` -- to pick up completions that happen after
`preprocess_pending()` already returned.
"""
function reconcile_gh_runner_preprocessing()
    rows = db_filter_status("author_back_de")
    pending = Tuple{String,Any}[]  # (label, gh_last_run_info) of dispatches not done yet
    for r in eachrow(rows)
        iter_df = db_filter_iteration(r.paper_id, r.round)
        nrow(iter_df) == 1 || continue
        iter = iter_df[1, :]

        ismissing(iter.preprocess_mode) && continue
        iter.preprocess_mode == "gh-runner" || continue

        if preprocess_completed(r.paper_id, r.round)
            mark_preprocessed!(r.paper_id, r.round)
            @info "✓ $(r.paper_slug) round $(r.round) preprocessing completed on gh-runner -- marked preprocessed"
        elseif !ismissing(iter.gh_org_repo)
            push!(pending, ("$(r.paper_slug) round $(r.round)", gh_last_run_info(iter.gh_org_repo, "round$(r.round)")))
        end
    end

    # one runner works the queue serially: if any dispatch is running, a long
    # "queued" on the others is just waiting, not a dead runner
    runner_busy = any(p -> p[2].status == "in_progress", pending)
    for (label, lastrun) in pending
        level, msg = gh_runner_pending_message(label, lastrun.status, lastrun.created_at; runner_busy)
        level == :warn ? @warn(msg) : @info(msg)
    end
end

"""
send packages to replicators

Operates on papers already in `"preprocessed"` status (see
`preprocess_pending()`/`reconcile_gh_runner_preprocessing()`,
JPE-Reproducibility/JPE.jl#61) -- preprocessing itself is no longer decided
here. Every row reaching this status, local or gh-runner, has already been
confirmed complete by `preprocess_completed()`, so the package (and its
README) is guaranteed to already be on the repo branch.
"""
function dispatch()
    rows = db_filter_status("preprocessed")

    # p = papers
    for r in eachrow(rows)
        cid = case_id(r.journal,r.surname_of_author,r.paper_id,r.round)
        println("dispatch $cid ?")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option
        if request(yes_no_menu) == 1
            # Stage R (LLM README review, see readme_review.jl) is a separate paid
            # `claude` call and deliberately NOT part of preprocess()'s automatic
            # Stage A-D run -- ask here, right before assigning, so a "yes" means its
            # output is already on disk by the time assign() builds the replicator
            # checklist (see build_replicator_checklist) that gets linked in the
            # assignment email. A "no" or a failure here does not block assignment --
            # the checklist just degrades gracefully to "(not available)" for Stage R.
            println(">>> run Stage R (LLM README review, paid) for $cid before assigning?")
            readme_review_menu = RadioMenu(["Yes", "No"])
            if request(readme_review_menu) == 1
                try
                    review_paper_readme(r.paper_id)
                catch e
                    @warn "Stage R README review failed for $cid -- assigning without it" exception = e
                end
            end

            assign(r.paper_id)  # needs to prompt for which replicator
        else
            println("skipping $cid")
        end
    end

    @info "updating replicator workload"
    replicator_workload_report(; save_csv=false, csv_path=nothing, update_gsheet=true)

    @info "updating replicator assignments"
    replicator_assignments( )

    @info "creating backup"
    db_bk_create()

end


"""
    audit_gh_runner_backlog() -> DataFrame

Find iterations dispatched via the self-hosted gh-runner (`preprocess(...)` with
the "gh-runner" choice, recorded as `iterations.preprocess_mode == "gh-runner"`)
whose `replication-package/` folder never landed on the repo branch — i.e. the
`precheck.yml` workflow run never completed (e.g. the self-hosted runner machine
was offline). Also reports the status of the most recent workflow run on that
branch — a run stuck on "queued" is the tell that the runner never picked it up.

Returns a DataFrame with columns: paper_id, round, gh_org_repo, run_status.
"""
function audit_gh_runner_backlog()
    rows = with_db() do con
        DBInterface.execute(con,
            "SELECT paper_id, round, gh_org_repo FROM iterations WHERE preprocess_mode = 'gh-runner'") |> DataFrame
    end

    out = DataFrame(paper_id=String[], round=Int[], gh_org_repo=String[], run_status=String[])
    for r in eachrow(rows)
        (ismissing(r.gh_org_repo) || ismissing(r.round)) && continue
        if !preprocess_completed(r.paper_id, r.round)
            branch = "round$(r.round)"
            push!(out, (r.paper_id, r.round, r.gh_org_repo, gh_last_run_status(r.gh_org_repo, branch)))
        end
    end
    out
end

"""
    redispatch_gh_runner(missing::DataFrame)

Re-trigger `precheck.yml` (via `workflow_dispatch`) for each row of `missing`
(as returned by `audit_gh_runner_backlog`). Use once the self-hosted runner is
confirmed back online — this re-fires the existing branch's workflow directly,
without repeating the Dropbox-link/repo-setup steps of `preprocess`.
"""
function redispatch_gh_runner(missing::DataFrame)
    for r in eachrow(missing)
        branch = "round$(r.round)"
        @info "re-triggering precheck.yml for $(r.gh_org_repo)@$branch"
        run(`gh workflow run precheck.yml --repo $(r.gh_org_repo) --ref $branch`)
    end
end


function mycp(src::AbstractString, dst::AbstractString; recursive::Bool = false, force::Bool=false)
    cmd = Sys.iswindows() ? `cmd /c copy` : `cp`
    force_option = Sys.iswindows() ? (force ? `/y` : `/-y`) : (force ? `-f` : `-n`)
    recursive_option = Sys.iswindows() ? (recursive ? `/r` : ``) : (recursive ? `-r` : ``)
    cmd = `$cmd $force_option`
    cmd = `$cmd $recursive_option`
    run(`$cmd $src $dst`)
end

"""
Display replicators in a tabular view grouped by OS
"""
function display_replicators()
    rs_normalized = read_replicators()

    # Function to normalize OS names to just the main family
    function normalize_os(os_string)
        os_lower = lowercase(string(os_string))
        if occursin("windows", os_lower) || occursin("win", os_lower)
            return "Windows"
        elseif occursin("mac", os_lower) || occursin("darwin", os_lower) || occursin("osx", os_lower)
            return "macOS"
        elseif occursin("linux", os_lower) || occursin("ubuntu", os_lower) || occursin("debian", os_lower) || occursin("centos", os_lower) || occursin("fedora", os_lower)
            return "Linux"
        else
            return "Other"
        end
    end
    
    # Add normalized OS column
    rs_normalized.os_family = [normalize_os(os) for os in rs_normalized.os]

    rs_normalized.current_workload .= Int.(rs_normalized.current_workload)
    
    # Group by normalized OS
    os_families = unique(rs_normalized.os_family)
    
    # Calculate column width based on terminal width and number of OS families
    terminal_width = 120  # Assume reasonable terminal width
    padding = 4  # Space between columns
    column_width = div(terminal_width - (length(os_families) - 1) * padding, length(os_families))
    
    # Create panels for each OS family
    os_panels = []
    
    for os_family in sort(os_families)  # Sort for consistent ordering
        # Filter replicators for this OS family
        family_replicators = filter(r -> r.os_family == os_family, eachrow(rs_normalized))
        
        # Create content for this OS family
        content_lines = String[]
        
        for r in family_replicators
            # Format name and email
            name = "$(r.name) $(r.surname)"
            email = r.email
            
            # Add workload indicator if > 0
            if r.current_workload > 0
                email = "$email ($(r.current_workload))"
                name = "{bold}$name{/bold}"
                email = "{bold}$email{/bold}"
            end
            
            # Apply color based on availability
            if r."can_take_+1_package" == "No"
                name = "{red}$name{/red}"
                email = "{red}$email{/red}"
            else
                name = "{green}$name{/green}"
                email = "{green}$email{/green}"
            end
            
            # Add to content (name on one line, email on next, then empty line)
            push!(content_lines, name)
            push!(content_lines, email)
            push!(content_lines, "")  # Empty line between replicators
        end
        
        # Remove the last empty line if it exists
        if !isempty(content_lines) && content_lines[end] == ""
            pop!(content_lines)
        end
        
        # Create panel for this OS family
        content = isempty(content_lines) ? "No replicators" : join(content_lines, "\n")
        
        panel = Term.Panel(
            content,
            title = os_family,
            width = column_width,
            fit = false,  # Don't auto-fit, use specified width
            justify = :left
        )
        
        push!(os_panels, panel)
    end
    
    # Combine panels horizontally with spacing
    if !isempty(os_panels)
        final_layout = os_panels[1]
        
        for i in 2:length(os_panels)
            spacer = " "^padding  # Create spacing between columns
            final_layout = final_layout * spacer * os_panels[i]
        end
        
        println(final_layout)
    else
        println("No replicators found.")
    end
end

"""
    replicator_available(rs, email)

True iff `email` has `can_take_+1_package == "Yes"` in the replicators table `rs`
(as returned by `read_replicators()`). Missing rows or a missing/non-"Yes" value
are treated as unavailable.
"""
function replicator_available(rs, email)
    row = filter(r -> r.email == email, eachrow(rs))
    isempty(row) && return false
    val = first(row)."can_take_+1_package"
    !ismissing(val) && val == "Yes"
end

"""
Interactively select replicators for a paper
"""
function select_replicators(paperID)
    # Get relevant row from iterations table
    # By default, get the highest round number
    i = @chain db_df("iterations") begin
        @subset(:paper_id .== paperID)
    end
    
    # Initialize variables for previous replicators
    prev_replicator1 = nothing
    prev_replicator2 = nothing
    
    # Check if this is a subsequent round
    if maximum(i.round) > 1
        last_round_data = @chain i begin
            @subset(:round .== (maximum(:round) .- 1))
            first()  # Get the first (and should be only) row
        end
        
        # Store previous replicators
        prev_replicator1 = last_round_data.replicator1
        prev_replicator2 = last_round_data.replicator2
    end
    
    # Get current iteration data
    current_iteration = @chain i begin
        @subset(:round .== maximum(:round))
        first()
    end
    first_iteration = @chain i begin
        @subset(:round .== 1)
    end
    
    # Get available replicators
    rs = read_replicators()
    
    # Display replicators in a tabular view grouped by OS
    display_replicators()
    
    # Create interactive menu for primary replicator selection
    println("\n📋 Select primary replicator for paper ID: $paperID")
    
    # Create options array with display text and email value
    options = []
    for r in eachrow(rs)
        email = r.email
        name = r.name
        
        # Mark previous replicators with a prefix instead of highlighting
        if (!isnothing(prev_replicator1) && !ismissing(prev_replicator1)) && email == prev_replicator1
            display_text = "🔄 $name ($email) [previous primary]"
        elseif (!isnothing(prev_replicator2) && !ismissing(prev_replicator2)) && email == prev_replicator2
            display_text = "🔄 $name ($email) [previous secondary]"
        else
            display_text = "$name ($email)"
        end

        replicator_available(rs, email) || (display_text *= " ⚠️ UNAVAILABLE")

        push!(options, display_text => email)
    end
    
    # Find index to preselect
    preselect_idx = 1  # Default to first option
    if !isnothing(prev_replicator1)
        # Find index of prev_replicator1 in options
        for (idx, (_, email)) in enumerate(options)
            if email == prev_replicator1
                preselect_idx = idx
                break
            end
        end
    end
    
    # Display menu for primary replicator selection; re-prompt if the DE picks
    # an unavailable replicator and doesn't want to proceed anyway.
    local primary_email
    while true
        primary_menu = RadioMenu([opt[1] for opt in options])
        primary_choice = request(primary_menu)

        # Handle cancellation (if Esc is pressed)
        if primary_choice == -1
            println("Selection cancelled. Using first option as default.")
            primary_choice = 1
        end

        candidate_email = options[primary_choice][2]

        if replicator_available(rs, candidate_email)
            primary_email = candidate_email
            break
        end

        println("\n⚠️  $(options[primary_choice][1]) is marked unavailable (can't take +1 package).")
        confirm_menu = RadioMenu(["Pick a different replicator", "Proceed anyway"])
        if request(confirm_menu) == 2
            primary_email = candidate_email
            break
        end
    end

    # Get name of primary replicator
    primary_name = filter(r -> r.email == primary_email, eachrow(rs))[1].name
    
    # Ask if a second replicator is needed
    println("Do you want to assign a second replicator?")
    yes_no_menu = RadioMenu(["No", "Yes"])  # Default is first option (No)
    use_second = request(yes_no_menu) == 2  # Returns true if "Yes" is selected
    
    secondary_email = nothing
    secondary_name = nothing
    
    if use_second
        println("\n📋 Select secondary replicator:")
        
        # Filter out the primary replicator from options
        secondary_options = filter(opt -> opt[2] != primary_email, options)
        
        # If there's a previous second replicator, preselect it
        preselect_idx = 1  # Default to first option
        if !isnothing(prev_replicator2) && !ismissing(prev_replicator2)
            # Find index of prev_replicator2 in secondary_options
            for (idx, (_, email)) in enumerate(secondary_options)
                if email == prev_replicator2
                    preselect_idx = idx
                    break
                end
            end
        end
        
        # Display menu for secondary replicator selection; re-prompt if the DE
        # picks an unavailable replicator and doesn't want to proceed anyway.
        while true
            secondary_menu = RadioMenu([opt[1] for opt in secondary_options])
            secondary_choice = request(secondary_menu)

            # Handle cancellation (if Esc is pressed)
            if secondary_choice == -1
                println("Selection cancelled. Using first option as default.")
                secondary_choice = 1
            end

            candidate_email = secondary_options[secondary_choice][2]

            if replicator_available(rs, candidate_email)
                secondary_email = candidate_email
                break
            end

            println("\n⚠️  $(secondary_options[secondary_choice][1]) is marked unavailable (can't take +1 package).")
            confirm_menu = RadioMenu(["Pick a different replicator", "Proceed anyway"])
            if request(confirm_menu) == 2
                secondary_email = candidate_email
                break
            end
        end

        # Get name of secondary replicator
        secondary_name = filter(r -> r.email == secondary_email, eachrow(rs))[1].name
    end
    
    # Return selected replicators and related information
    return (
        primary_email = primary_email,
        primary_name = primary_name,
        secondary_email = secondary_email,
        secondary_name = secondary_name,
        current_round = maximum(i.round),
        current_iteration = current_iteration,
        first_iteration = first_iteration,
        is_subsequent_round = maximum(i.round) > 1
    )
end

"""
Assign selected replicators to a paper and update database
"""
function assign_replicators(paperID, selection)
    # Unpack selection
    primary_email = selection.primary_email
    primary_name = selection.primary_name
    secondary_email = selection.secondary_email
    secondary_name = selection.secondary_name
    current_round = selection.current_round
    current_iteration = selection.current_iteration
    is_subsequent_round = selection.is_subsequent_round
    first_iteration = selection.first_iteration
    
    # Send email to replicators
    # Get necessary information for email
    download_url = replace(dbox_link_at_path(current_iteration.file_request_path, dbox_token), "dl=0" => "dl=1")
    repo_url = current_iteration.github_url

    # Create case ID for email
    paper_row = db_df_where("papers", "paper_id", paperID)[1, :]
    caseID = case_id(paper_row.journal, paper_row.surname_of_author, paperID, current_round)

    # Best-effort: build the deterministic replicator checklist (Stage D/B/R/refine
    # signal aggregated, see replicator_checklist.jl), commit+push it (and anything
    # else sitting under generated/ -- e.g. Stage R's report-readme-review.md --
    # that was generated but never pushed, see gh_commit_and_push_generated!), and
    # link straight to it on GitHub. A failure anywhere here (e.g. Stage D/R never
    # ran for this paper) must not block the actual assignment, so it just falls
    # back to no checklist link -- the email still gets sent either way.
    checklist_url = try
        build_replicator_checklist(paperID; round = current_round)
        repo_path = joinpath(get_dbox_loc(paper_row.journal, paper_row.paper_slug, current_round; full = true), "repo")
        gh_commit_and_push_generated!(repo_path, "Replicator checklist + generated reports for assignment")
        "$(repo_url)/blob/round$(current_round)/generated/report-replicator-checklist.md"
    catch e
        @warn "could not build/push replicator checklist for $paperID round $current_round -- assigning without it" exception = e
        nothing
    end

    # Update database entries using robust status update pattern
    update_paper_status(paperID, "preprocessed", "with_replicator") do con
            # Send email
        if !isnothing(secondary_email)
            gmail_assign(primary_name, primary_email, caseID, download_url, repo_url,
                        first2=secondary_name, email2=secondary_email, back=is_subsequent_round, checklist_url=checklist_url)
        else
            gmail_assign(primary_name, primary_email, caseID, download_url, repo_url, back=is_subsequent_round, checklist_url=checklist_url)
        end
        # Update iterations table
        DBInterface.execute(con, """
        UPDATE iterations
        SET replicator1 = ?, date_assigned_repl = ?
        WHERE paper_id = ? AND round = ?
        """, (primary_email, today(), paperID, current_round))
        
        if !isnothing(secondary_email)
            DBInterface.execute(con, """
            UPDATE iterations
            SET replicator2 = ?
            WHERE paper_id = ? AND round = ?
            """, (secondary_email, paperID, current_round))
        end
        
        # Get submission time from Dropbox and update
        submit_time = dbox_fr_submit_time(dbox_token, current_iteration.file_request_path)
        if !isnothing(submit_time)
            DBInterface.execute(con, """
            UPDATE iterations
            SET date_arrived_from_authors = ?
            WHERE paper_id = ? AND round = ?
            """, (Date(submit_time), paperID, current_round))
        end
        
        return (primary=primary_email, secondary=secondary_email)
    end
    
    # SECURITY UPGRADE PATH (dormant):
    #   If password-protected Dropbox links are enabled (see preprocess.jl and
    #   PROPOSAL.md), uncomment the line below to display the password at
    #   assignment time so the DE can share it with the replicator via Slack.
    # _show_dropbox_password_for_assignment(paperID, current_round, primary_email)

    println("✅ Successfully assigned paper $(paperID) to replicators")
    println()
    return (primary=primary_email, secondary=secondary_email)
end


"""
    archive_replicator_hours!(con, paperID, round, rep1, rep2)

Move the hours logged on the `iterations` row for (`paperID`, `round`) into
`replicator_hours_prior` under `rep1`/`rep2` (the replicators who did the work),
then clear the completion fields on the live row so the next replicator starts
clean. No-op if no hours are logged. Returns the number of archived rows.
Must run inside an open transaction on `con`.
"""
function archive_replicator_hours!(con, paperID, round, rep1, rep2)
    db_ensure_prior_hours_table!(con)
    it = DataFrame(DBInterface.execute(con, """
        SELECT hours1, hours2, date_assigned_repl, date_completed_repl, comments, billed_at, billed_period
        FROM iterations WHERE paper_id = ? AND round = ?
    """, (paperID, round)))
    nrow(it) == 1 || error("No iteration found for $paperID round $round")
    r = it[1, :]
    n = 0
    for (rep, h) in ((rep1, r.hours1), (rep2, r.hours2))
        (ismissing(rep) || isnothing(rep) || ismissing(h)) && continue
        DBInterface.execute(con, """
            INSERT INTO replicator_hours_prior
            (paper_id, round, replicator, hours, date_assigned_repl, date_completed_repl, comments, billed_at, billed_period, archived_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, (paperID, round, rep, Float64(h), r.date_assigned_repl, coalesce(r.date_completed_repl, today()),
              r.comments, r.billed_at, r.billed_period, Dates.now()))
        n += 1
    end
    if n > 0
        DBInterface.execute(con, """
            UPDATE iterations
            SET hours1 = NULL, hours2 = NULL, date_completed_repl = NULL, is_success = NULL,
                billed_at = NULL, billed_period = NULL
            WHERE paper_id = ? AND round = ?
        """, (paperID, round))
    end
    return n
end

"""
    reassign_replicator(paperID)

Reassign the current round's replicator(s) for `paperID` to someone else —
e.g. the original replicator became unavailable and their Dropbox download
link expired. Unlike `assign`/`assign_replicators`, this does NOT require the
paper to be in `author_back_de` status: it operates on a paper already
`with_replicator`, regenerates the package download link (this transparently
handles an expired link), overwrites `replicator1`/`replicator2` for the
current round, and sends a fresh assignment email to the newly selected
replicator(s) only. The old replicator is not notified. The paper's `status`
is left unchanged. Hours already logged by the outgoing replicator(s) are
archived in `replicator_hours_prior` (still billable to them) and the live
iteration's completion fields are cleared.
"""
function reassign_replicator(paperID)
    paper_row_df = db_filter_paper(paperID)
    nrow(paper_row_df) == 1 || error("Paper ID $paperID not found or has multiple entries")
    paper_row = paper_row_df[1, :]
    current_status = paper_row.status

    # Interactively pick new replicator(s) for the current round
    selection = select_replicators(paperID)

    old_iter = db_filter_iteration(paperID, selection.current_round)
    nrow(old_iter) == 1 || error("No iteration found for $paperID round $(selection.current_round)")
    old_replicator1 = old_iter[1, :replicator1]
    old_replicator2 = old_iter[1, :replicator2]

    # Regenerate the package download link (also fixes an expired one)
    download_url = dbox_link_at_path(selection.current_iteration.file_request_path, dbox_token)
    repo_url = selection.current_iteration.github_url
    caseID = case_id(paper_row.journal, paper_row.surname_of_author, paperID, selection.current_round)

    # Reuse the status-transition machinery as a no-op transaction wrapper
    # (from_status == to_status == current_status), so we get the same
    # transactional guarantees as assign_replicators without touching status.
    result = update_paper_status(paperID, current_status, current_status) do con
        # keep the outgoing replicator(s)' logged hours payable, off the live row
        archive_replicator_hours!(con, paperID, selection.current_round, old_replicator1, old_replicator2)

        if !isnothing(selection.secondary_email)
            gmail_assign(selection.primary_name, selection.primary_email, caseID, download_url, repo_url,
                        first2=selection.secondary_name, email2=selection.secondary_email, back=true)
        else
            gmail_assign(selection.primary_name, selection.primary_email, caseID, download_url, repo_url, back=true)
        end

        DBInterface.execute(con, """
        UPDATE iterations
        SET replicator1 = ?, date_assigned_repl = ?
        WHERE paper_id = ? AND round = ?
        """, (selection.primary_email, today(), paperID, selection.current_round))

        # Always overwrite replicator2 (including clearing it to NULL if no
        # secondary was picked this time), so a stale prior secondary doesn't linger.
        DBInterface.execute(con, """
        UPDATE iterations
        SET replicator2 = ?
        WHERE paper_id = ? AND round = ?
        """, (selection.secondary_email, paperID, selection.current_round))

        return (primary=selection.primary_email, secondary=selection.secondary_email)
    end

    println("✅ Reassigned paper $(paperID) round $(selection.current_round)")
    old_str = ismissing(old_replicator2) || isnothing(old_replicator2) ? "$(old_replicator1)" : "$(old_replicator1), $(old_replicator2)"
    new_str = isnothing(result.secondary) ? "$(result.primary)" : "$(result.primary), $(result.secondary)"
    println("   old: $(old_str)")
    println("   new: $(new_str)")
    println()

    return result
end

function _show_dropbox_password_for_assignment(paperID, round, primary_email)
    iter = db_filter_iteration(paperID, round)
    if nrow(iter) == 0
        return
    end
    password = iter[1, :dropbox_password]
    if ismissing(password) || isnothing(password)
        return
    end

    println()
    println("="^70)
    println("DROPBOX PASSWORD — share with replicator via Slack DM")
    println("  Paper:     $paperID  Round $round")
    println("  Replicator: $primary_email")
    println()
    println("  Password:  $password")
    println()
    println("Suggested Slack message:")
    println("────────────────────────────────────────")
    p = db_filter_paper(paperID)
    slug = nrow(p) > 0 ? p[1, :paper_slug] : paperID
    println("Hi! Password for $slug R$round: $password")
    println("Use this to download from the Dropbox link in your assignment email.")
    println("────────────────────────────────────────")
    println()
    println("Press Enter when sent...")
    println("="^70)
    readline()
end


"""
    get_dropbox_password(paperID, round)

Retrieve and display the Dropbox password stored for a paper/round.
Useful if the replicator loses the password after initial assignment.
"""
function get_dropbox_password(paperID, round)
    iter = db_filter_iteration(paperID, round)
    if nrow(iter) == 0
        error("No iteration found for $paperID R$round")
    end
    password = iter[1, :dropbox_password]
    if ismissing(password) || isnothing(password)
        error("No password stored for $paperID R$round — was preprocess() run after the schema migration?")
    end

    p = db_filter_paper(paperID)
    slug = nrow(p) > 0 ? p[1, :paper_slug] : paperID

    println()
    println("Password for $paperID R$round: $password")
    println()
    println("Suggested Slack message:")
    println("────────────────────────────────────────")
    println("Password for $slug R$round: $password")
    println("Use with the Dropbox link from your assignment email.")
    println("────────────────────────────────────────")

    return password
end

"""
assigns the latest round of a paper to replicators
"""
function assign(paperID)
    # Select replicators
    selection = select_replicators(paperID)
    
    # Assign replicators
    return assign_replicators(paperID, selection)
end

"""
    dispatch_remote_replication(paperID; deadline_days::Int = 20)

For a paper undergoing remote replication: look up the current round's replicator(s)
from `iterations`, (re)create a Dropbox upload link for their results in the paper's
current-round folder, reset the expiration on both that upload link and the package
download link to `deadline_days` from now, and draft the instructions email
(`gmail_remote_replication`).

The upload link is persisted to `iterations.replicator_upload_id/_url` so repeat calls
reset the same link's deadline in place instead of spawning a new one each time.
"""
function dispatch_remote_replication(paperID; deadline_days::Int = 20)
    paper = db_filter_paper(paperID)
    nrow(paper) == 1 || error("Paper ID $paperID not found or has multiple entries")
    r = NamedTuple(paper[1, :])

    iter_df = db_filter_iteration(paperID, r.round)
    nrow(iter_df) == 1 || error("No iteration found for $paperID round $(r.round)")
    iter = NamedTuple(iter_df[1, :])

    ismissing(iter.replicator1) && error("No replicator assigned yet for $paperID round $(r.round)")

    reps = read_replicators()
    rep_name(email) = begin
        row = filter(rr -> rr.email == email, eachrow(reps))
        isempty(row) ? split(email, "@")[1] : first(row).name
    end

    rep1_email = iter.replicator1
    rep1_name = rep_name(rep1_email)
    rep2_email = ismissing(iter.replicator2) ? nothing : iter.replicator2
    rep2_name = isnothing(rep2_email) ? nothing : rep_name(rep2_email)

    caseID = case_id(r.journal, r.surname_of_author, paperID, r.round)

    # --- upload link: create once, reset deadline in place on repeat dispatches ---
    upload_id, upload_url = if ismissing(iter.replicator_upload_id)
        dest = joinpath(get_dbox_loc(r.journal, r.paper_slug, r.round), "replicator-upload")
        fr = dbox_create_file_request(dest, "$caseID results upload", dbox_token; deadline_days = deadline_days)
        isnothing(fr) && error("Failed to create upload file request for $paperID")
        fr["id"], fr["url"]
    else
        dbox_update_fr_deadline(iter.replicator_upload_id, dbox_token, deadline_days)
        iter.replicator_upload_id, iter.replicator_upload_url
    end

    # --- download link: revoke + recreate to reset expiry (shared links have no update-in-place) ---
    old_download_url = dbox_link_at_path(iter.file_request_path, dbox_token)
    dbox_revoke_link(old_download_url, dbox_token)
    download_url = dbox_link_at_path(iter.file_request_path, dbox_token; expiry = deadline_days)

    robust_db_operation() do con
        DBInterface.execute(con, """
        UPDATE iterations
        SET replicator_upload_id = ?, replicator_upload_url = ?
        WHERE paper_id = ? AND round = ?
        """, (upload_id, upload_url, paperID, r.round))
    end

    gmail_remote_replication(
        r.firstname_of_author, r.email_of_author,
        rep1_name, rep1_email,
        caseID, download_url, iter.github_url, upload_url;
        author_first2 = ismissing(r.email_of_second_author) ? nothing : r.firstname_of_author,
        author_email2 = ismissing(r.email_of_second_author) ? nothing : r.email_of_second_author,
        rep_first2 = rep2_name, rep_email2 = rep2_email,
        draft = true
    )

    @info "Remote replication draft prepared for $caseID (deadline $(today() + Day(deadline_days)))"
    return (upload_url = upload_url, download_url = download_url)
end

function reports_to_process()
    robust_db_operation() do con
        db_ensure_prior_hours_table!(con)
        # This query finds reports that haven't been fully processed in iterations
        DataFrame(DBInterface.execute(con, """
            SELECT r.*
            FROM reports r
            LEFT JOIN iterations i ON r.paper_id = i.paper_id AND r.round = i.round
            WHERE (i.date_completed_repl IS NULL
               OR i.replicator1 IS NULL
               OR i.replicator1 <> r.email_of_replicator_1)
              -- ignore reports by replicators whose hours were archived on reassignment
              AND NOT EXISTS (
                  SELECT 1 FROM replicator_hours_prior p
                  WHERE p.paper_id = r.paper_id AND p.round = r.round
                    AND p.replicator = r.email_of_replicator_1)
              -- only the latest report per paper/round counts
              AND r.timestamp = (SELECT max(r2.timestamp) FROM reports r2
                                 WHERE r2.paper_id = r.paper_id AND r2.round = r.round)
        """))
    end
end



function reports_2_iterations()
    [
        ("replicator1", :email_of_replicator_1),
        ("replicator2", :email_of_replicator_2),
        ("hours1", :hours_replicator_1),
        ("hours2", :hours_replicator_2),
        ("is_success", :is_success),
        ("software", :software_used_in_package),
        ("is_confidential", :is_confidential),
        ("is_confidential_shared", :shared_confidential),
        ("is_remote", :is_remote),
        ("is_HPC", :is_HPC),
        ("runtime_code_hours", :running_time_of_code),
        ("data_statement", :data_statement),
        ("repl_comments", :comments),
        ("date_completed_repl", :timestamp)
    ]
end

"""
    collect_reports()

Debug version of collect_reports that updates each field individually to identify type mismatches.
This function:
1. Reads new reports from Google form
2. Makes a backup of iterations
3. For each report, updates fields one at a time with detailed logging
4. Only updates paper status if all fields are successfully updated
"""
function collect_reports(;verbose = false)
    # First, read any new reports from the Google form
    read_google_reports(; append = true)
    
    # Make a backup of iterations
    db_write_backup("iterations", db_df("iterations"))
    
    to_process = reports_to_process()
    
    if nrow(to_process) > 0
        @info "Found $(nrow(to_process)) reports to process"
        
        # Process each report individually with proper error handling
        for r in eachrow(to_process)
            if verbose
                println("Processing report for paper $(r.paper_id), round $(r.round)")
            end
            
            # Track if all updates succeed
            all_updates_successful = true
            
            # Define the fields to update and their corresponding values
            # This maps field names to their values in the report
       
            
            # Update each field individually
            for (field, value_sym) in reports_2_iterations()
                try
                    if verbose
                        println("  Updating field: $field with value: $(r[value_sym])
                        ")
                    end
                    
                    # Special handling for date_completed_repl which needs Date conversion
                    value = value_sym == :timestamp ? Date(r[value_sym]) : r[value_sym]
                    
                    # Use robust_db_operation for each field update
                    robust_db_operation() do con
                        stmt = DBInterface.prepare(con, """
                        UPDATE iterations
                        SET $field = ?
                        WHERE paper_id = ? AND round = ?
                        """)
                        
                        DBInterface.execute(stmt, (value, r.paper_id, r.round))
                    end
                    
                    if verbose
                        println("  ✓ Successfully updated $field")
                    end
                catch e
                    println("  ❌ Error updating $field: $e")
                    println("  Value type: $(typeof(r[value_sym]))")
                    println("  Value: $(r[value_sym])")
                    all_updates_successful = false
                end
            end
            
            # Only update paper status if all fields were successfully updated
            if all_updates_successful
                try
                    if verbose
                        println("All fields updated successfully, updating paper status...")
                    end
                    
                    # Update paper status outside of update_paper_status to avoid transaction issues
                    robust_db_operation() do con
                        # First check if paper exists and has the expected status
                        paper_query = """
                        SELECT status FROM papers WHERE paper_id = ?
                        """
                        paper_result = DataFrame(DBInterface.execute(con, paper_query, (r.paper_id,)))
                        
                        if nrow(paper_result) == 0
                            error("Paper ID $(r.paper_id) not found")
                        end
                        
                        current_status = paper_result[1, :status]
                        if current_status != "with_replicator"
                            error("Paper ID $(r.paper_id) has status '$current_status', expected 'with_replicator'")
                        end
                        
                        # Update the status
                        DBInterface.execute(con, """
                        UPDATE papers
                        SET status = ?
                        WHERE paper_id = ?
                        """, ("replicator_back_de", r.paper_id))

                        # update paper metadata from iterations
                        db_update_paper_iterations_info(con, r.paper_id)

                    end
                    
                    if verbose
                        println("✓ Successfully updated paper status to 'replicator_back_de'")
                    end
                    @info "updating workloads"
                    replicator_workload_report(update_gsheet=true)
                
                    @info "updating replicator assignments on gsheet"
                    replicator_assignments( )
                catch e
                    println("❌ Error updating paper status: $e")
                end
            else
                println("⚠️ Not updating paper status due to field update failures")
            end
            
            println("Completed processing report for paper $(r.paper_id), round $(r.round)")
            println("---------------------------------------------------------")
        end
        
        return to_process
    else
        @info "No reports need processing"
        return nothing
    end
end

"""
    de_make_decision(paperID, decision)

Process the Data Editor's decision for a paper after reviewing replicator reports.

# Arguments
- `paperID`: The ID of the paper
- `decision`: One of "accept" or "revise"

# Returns
- The updated paper information
"""
function de_make_decision(paperID, decision)
    # Get paper information
    paper = db_filter_paper(paperID)
    if nrow(paper) != 1
        error("Paper ID $paperID not found or has multiple entries")
    end
    
    r = NamedTuple(paper[1, :])

    # Validate current status (revise reuses prepare_rnrs, which enforces its own status gate)
    if decision == "revise" && r.status != "replicator_back_de" && r.status != "author_back_de"
        error("Paper must be in either 'replicator_back_de' or 'author_back_de' status to process a decision")
    end


    # Process based on decision
    if decision == "accept"
        update_paper_status(paperID, r.status, "acceptable_package") do con
            # Update iterations table
            DBInterface.execute(con, """
            UPDATE iterations
            SET date_decision_de = ?, decision_de = 'accept'
            WHERE paper_id = ? AND round = ?
            """, (today(), paperID, r.round))

            if r.round > 1
                if ismissing(r.data_statement)
                    db_update_paper_iterations_info(con, r.paper_id, r.round-1)
                end
                # Copy replicators from previous round if current round has none assigned
                # (happens when paper is accepted directly from author_back_de without dispatch)
                DBInterface.execute(con, """
                UPDATE iterations AS cur
                SET replicator1 = prev.replicator1,
                    replicator2 = prev.replicator2
                FROM (SELECT replicator1, replicator2 FROM iterations
                      WHERE paper_id = ? AND round = ?) AS prev
                WHERE cur.paper_id = ? AND cur.round = ?
                  AND cur.replicator1 IS NULL
                """, (paperID, r.round-1, paperID, r.round))
            end
            
            # Send acceptance email to author
            gmail_g2g(r.firstname_of_author, r.paper_id, r.title,r.email_of_author, r.paper_slug, r.data_statement,email2 = ismissing(r.email_of_second_author) ? nothing : r.email_of_second_author, draft = true)
            
            return r
        end
    elseif decision == "revise"
        # Use the existing prepare_rnrs function but with robust status update
        println("Do you want to move on and send this RnR now or not?")
        yes_no_menu = RadioMenu(["No", "Yes"])  # Default is first option (No)
        if request(yes_no_menu) == 2 
            prepare_rnrs(paperID)
        else
            @info "decision for $paperID done"
            return
        end
    else
        error("Invalid decision: $decision. Must be one of 'accept' or 'revise'")
    end
end

"""
    finalize_publication(paperID)

Mark a paper as published after it has been published in the journal.
Prompt user for the DOI of the package in deposit, such that it
    can be added to the papers table.

    Also, delete archive material on dropbox at this point.

Function has 2 parts:
1. using the DOI argument, retrieve a list of MD5 hashes for all files
contained in the dataset on dataverse
2. Retrieve same list of MD5 hashes for content of replication package in local dropbox
3. Compare and report which files are different, if any
4. If all good
5. insert DOI in `papers` table
6. set paper status to "publish" on dataverse
7. Delete material from local dropbox (with interactive prompt and user confirmation)

# Arguments
- `paperID`: The ID of the paper
- `DOI`: DOI of package on dataverse

# Returns
- The updated paper information
"""
function finalize_publication(paperID,doi; check_files = true, max_pkg_size_gb = 5.0, folder_threshold_gb = 1.0)

    paper = db_filter_paper(paperID)
    if nrow(paper) == 1 && paper[1, :status] == "published_package"
        @warn "Paper $paperID is already logged as published (status = 'published_package'). Nothing to do."
        return
    end

    insert_package_doi!(paperID,doi)

    if check_files
        dv_get_file_report(paperID; max_pkg_size_gb = max_pkg_size_gb, folder_threshold_gb = folder_threshold_gb)
    end

    println("log paper as accepted in database?")
    yes_no_menu = RadioMenu(["yes","no"])  # Default is first option

    answer = request(yes_no_menu)
    if answer == 1
        # continue
        update_paper_status(paperID, "acceptable_package", "published_package") do con
            # Update papers table
            DBInterface.execute(con, """
            UPDATE papers
            SET date_published = ?
            WHERE paper_id = ?
            """, (today(), paperID))
        end
    else
        # exit without updating database.
        return
    end

    # --- post-publication cleanup ---

    paper = db_filter_paper(paperID)
    r = NamedTuple(paper[1, :])

    # 1. Offer to delete the Dropbox package
    println("\nDelete replication package from Dropbox?")
    dbox_menu = RadioMenu(["Yes — dryrun first", "Yes — delete now", "No"])
    dbox_answer = request(dbox_menu)

    if dbox_answer == 1
        delete_dropbox_paper(paperID; dryrun=true)
        println("\nProceed with real delete?")
        confirm_menu = RadioMenu(["Yes", "No"])
        if request(confirm_menu) == 1
            delete_dropbox_paper(paperID; dryrun=false)
            @info "Dropbox package deleted for $paperID"
        else
            @info "Dropbox deletion skipped"
        end
    elseif dbox_answer == 2
        delete_dropbox_paper(paperID; dryrun=false)
        @info "Dropbox package deleted for $paperID"
    else
        @info "Dropbox deletion skipped"
    end

    # 2. Send deletion reminder to replicator(s) of the last round
    println("\nSend data-deletion reminder to replicator(s)?")
    email_menu = RadioMenu(["Yes", "No"])
    if request(email_menu) == 1
        iter = db_filter_iteration(paperID, r.round)
        if nrow(iter) == 0
            @warn "No iteration found for $paperID round $(r.round) — skipping deletion reminder"
        else
            it = iter[1, :]
            slug = r.paper_slug
            cid = case_id(r.journal, r.surname_of_author, paperID, r.round)
            replicators_db = read_replicators()

            for (email_col,) in [(:replicator1,), (:replicator2,)]
                email = it[email_col]
                ismissing(email) && continue
                # look up first name from replicator list; fall back to email prefix
                name_row = filter(rr -> rr.email == email, eachrow(replicators_db))
                first_name = isempty(name_row) ? split(email, "@")[1] : first(name_row).name
                gmail_deletion_reminder(first_name, email, cid, slug, paperID)
                @info "Deletion reminder sent to $email"
            end
        end
    else
        @info "Deletion reminder skipped"
    end
end




function delete_dropbox_paper(paperID; round = nothing, dryrun = true)
    paper = db_filter_paper(paperID)
    if nrow(paper) != 1
        error("Paper ID $paperID not found or has multiple entries")
    end
    r = NamedTuple(paper[1,:])

    if isnothing(round)
        @info "deleting all rounds for $paperID"
        locallocs = [get_dbox_loc(r.journal, r.paper_slug, rr, full = true) for rr in 1:r.round]
    else
        @info "deleting round $round for $paperID"
        locallocs = [get_dbox_loc(r.journal, r.paper_slug, round, full = true)]
    end

    delete_location(locallocs,dryrun = dryrun )
end


function delete_location( locallocs::Array ;dryrun = true)

    NO_DELETE = ["thirdparty","preserve"]
    preserved = String[]
    
    # Delete files first
    for l in locallocs
        !isdir(l) && (@warn "path not found, skipping: $l"; continue)
        for (root, dirs, files) in walkdir(l)
            prs = filter(d -> any(x -> occursin(x, d), NO_DELETE), dirs)
            if length(prs) > 0
                println("preserving $prs")
                append!(preserved, joinpath.(root, prs))  # fixed
            end
            filter!(d -> !any(x -> occursin(x, d), NO_DELETE), dirs)
            for f in files
                filepath = joinpath(root, f)
                if !dryrun
                    rm(filepath, force = true)
                else
                    println("would delete: $filepath")
                end
            end
        end
    end
    
    # Remove empty directories (bottom-up)
    for l in locallocs
        !isdir(l) && continue
        for (root, dirs, files) in walkdir(l; topdown=false)  # bottom-up
            # Skip preserved directories
            any(x -> occursin(x, root), NO_DELETE) && continue
            
            if isempty(readdir(root))  # directory is empty
                if !dryrun
                    rm(root, force=true)
                else
                    println("would delete empty dir: $root")
                end
            end
        end
    end
    
    preserved
end


function report_pdf_path(r::NamedTuple)
    localloc = get_dbox_loc(r.journal, r.paper_slug, r.round, full = true)
    # Compute PDF path
    pdf_filename = "$(get_case_id(r.journal, r.paper_slug, r.round, fpath = false)).pdf"
    pdf_path = joinpath(localloc,"repo", pdf_filename)
    return pdf_path
end


function write_report(paperID)

    r,repo_path = gh_pull(paperID)

    # Validate current status
    if r.status != "replicator_back_de"
        error("Paper must be in 'replicator_back_de' status to prepare RnR report")
    end    
    
    # Rename the template file from TEMPLATE.qmd to the correct filename
    template_path = joinpath(repo_path, "TEMPLATE.qmd")
    report_filename = "$(get_case_id(r.journal, r.paper_slug, r.round, fpath = false)).qmd"
    report_path = joinpath(repo_path, report_filename)

    if isfile(template_path) && !isfile(report_path)
        cp(template_path, report_path)
        @info "Renamed template to $report_filename"
    elseif !isfile(template_path)
        @warn "Template file not found at $template_path"
    end    
   
    # Compute PDF path
    pdf_filename = "$(get_case_id(r.journal, r.paper_slug, r.round,fpath = false)).pdf"
    pdf_path = joinpath(repo_path, pdf_filename)
    println(pdf_path)
    println(report_pdf_path(r))
    @assert pdf_path == report_pdf_path(r)
    
   # Open VSCode
   
    println("open vscode to edit?")
    yes_no_menu = RadioMenu(["No", "Yes"])  # Default is first option (No)
    if request(yes_no_menu) == 2 
        run(`code $repo_path`)
    else
        @info "you need to compile the report somehow! and save it as $(pdf_path)"
    end
    
    
    @info """
    Report preparation started:
    1. Repository available at: $repo_path
    2. Report template renamed to: $report_filename (if needed)
    3. VSCode opened for editing
    
    IMPORTANT: After editing the report:
    1. Compile it to generate: $pdf_filename
    2. Commit your changes: git add . && git commit -m "Updated report"
    3. Push to GitHub: git push
    
    The GitHub repository is the source of truth for the report.
    The PDF will be used as an attachment in prepare_rnr.
    """
    
    return pdf_path
end


function prepare_rnrs(paperID)


    # Get paper information
    paper = db_filter_paper(paperID)
    if nrow(paper) != 1
        error("Paper ID $paperID not found or has multiple entries")
    end
    
    r = NamedTuple(paper[1, :])

    # Validate current status
    if r.status != "replicator_back_de"
        error("Paper must be in 'replicator_back_de' status to prepare RnR")
    end

    try
        @assert isfile(report_pdf_path(r))
        println("✅ pdf report found.")
    catch
        @warn "you need to compile the report to pdf first!"
        println("done?")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option 
        if request(yes_no_menu) == 1
            @assert isfile(report_pdf_path(r))
        else
            @assert isfile(report_pdf_path(r))
        end
    end


    # Use the robust status update pattern
    update_paper_status(paperID, "replicator_back_de", "with_author", do_update = true) do con
        # Get current iteration
        iter_query = """
        SELECT * FROM iterations 
        WHERE paper_id = ? AND round = ?
        """
        current_iter = DataFrame(DBInterface.execute(con, iter_query, (paperID, r.round))) |> allowmissing
        
        if nrow(current_iter) != 1
            error("Iteration not found for paper $paperID, round $(r.round)")
        end
        
        # Create new iteration for next round
        rnew = deepcopy(r)
        rnew = merge(rnew, (round = r.round + 1,))

        @debug "old round = $(r.round)"
        @debug "new round = $(rnew.round)"
        
        
        # Create new branch on repo
        gh_create_branch_on_github_from(r.gh_org_repo, "round$(r.round)", "round$(rnew.round)")
        
        # Insert new iteration row
        new_iters = copy(current_iter)
        new_iter = new_iters[1,:] # creates a dataframerow

        new_iter.round = rnew.round
        new_iter.date_with_authors = today()
        
        # Clear fields that should be reset for new iteration
        for field in union([i[1] for i in JPE.reports_2_iterations() ], string.([:replicator1,:replicator2, :hours1, :hours2, :is_success, :date_arrived_from_authors, :date_assigned_repl, :date_completed_repl,:date_decision_de, :decision_de]))
            if hasproperty(new_iter, field)
                new_iter[field] = missing
            end
        end

        # # Set up Dropbox structure for new iteration
        setup_dropbox_structure!(new_iter, dbox_token)

        sleep(1)  # safety break

        # # Register the new iteration
        DuckDB.register_data_frame(con, DataFrame(new_iter), "new_iter")
        DBInterface.execute(con, "INSERT INTO iterations SELECT * FROM new_iter")
        
        # where is the report pdf?
        attachfile = report_pdf_path(r)
        @debug attachfile
        
        # Prepare email draft
        gmail_rnr(r.firstname_of_author, r.paper_id, r.title, new_iter.file_request_url_pkg, 
                 r.email_of_author, attachfile,
                 email2 = ismissing(r.email_of_second_author) ? nothing : r.email_of_second_author)

        # Update papers table with new round and file request ids
        DBInterface.execute(con, """
        UPDATE papers
        SET round = ?,
        date_with_authors = ?,
        file_request_id_pkg = ?,
        file_request_id_paper = ?
        WHERE paper_id = ?
        """, (rnew.round, new_iter.date_with_authors, new_iter.file_request_id_pkg, new_iter.file_request_id_paper, paperID))

        # Update old iteration with decision
        DBInterface.execute(con, """
        UPDATE iterations
        SET date_decision_de = ?, decision_de = 'rnr'
        WHERE paper_id = ? AND round = ?
        """, (today(), paperID, r.round))
        
        return new_iter
    end
end


function monitor_file_requests()
    # Filter papers for status "with_author" or "new_arrival"
    i = @chain db_df("papers") begin
        subset(:status => ByRow(.∈(Ref(["with_author","new_arrival"]))))
        select(:status, :paper_id)
        leftjoin(db_df("iterations"), on = [:paper_id])
        groupby(:paper_id)
        subset(:round => (x -> x .== maximum(x)))
        combine(identity)  # or select the columns you want
    end

    pkg_arrived = NamedTuple[]
    pkg_waiting = NamedTuple[]
    pap_arrived = NamedTuple[]
    pap_waiting = NamedTuple[]

    @info "checking packages..."
    for r in eachrow(i)
        try
            # Get file_request id and check whether arrived
            println("  📦 $(r.paper_slug)")

            if dbox_fr_arrived(dbox_token, r.file_request_id_pkg)["file_count"] > 0
                push!(pkg_arrived, (journal = r.journal, paper_id = r.paper_id, round = r.round, slug = r.paper_slug))
                println("File request arrived! ✅")
            else
                push!(pkg_waiting, (journal = r.journal, paper_id = r.paper_id, round = r.round, slug = r.paper_slug))
            end

            if dbox_fr_arrived(dbox_token, r.file_request_id_paper)["file_count"] > 0
                push!(pap_arrived, (journal = r.journal, paper_id = r.paper_id, round = r.round, slug = r.paper_slug))
            else
                push!(pap_waiting, (journal = r.journal, paper_id = r.paper_id, round = r.round, slug = r.paper_slug))
            end
        catch e
            @warn "Error checking file requests for $(r.paper_slug): $e"
        end
    end
    
    waiting = DataFrame(pkg_waiting)
    papwaiting = DataFrame(pap_waiting)
    arrived = DataFrame(pkg_arrived)
    df_reminders = nothing

    if (nrow(arrived) > 0) && (nrow(papwaiting) > 0)
        reminders = intersect(arrived.paper_id, papwaiting.paper_id)  
        if length(reminders) > 0
            df_reminders = @chain papwaiting begin
                subset(:paper_id => ByRow(∈(reminders)))
            end
        end
    end

    # Use robust status updates
    if (nrow(arrived) > 0)
        for a in eachrow(arrived)
            try
                # Get the file request path from iterations
                iter = @chain db_df("iterations") begin
                    @subset(:paper_id .== a.paper_id)
                    @subset(:round .== a.round)
                    first()
                end
                
                update_paper_status(a.paper_id, "with_author", "author_back_de") do con
                    # Update iterations table with arrival date
                    # submit_time = dbox_fr_submit_time(dbox_token, iter.file_request_path)
                    submit_time = today()
                    if !isnothing(submit_time)
                        DBInterface.execute(con, """
                        UPDATE iterations
                        SET date_arrived_from_authors = ?
                        WHERE paper_id = ? AND round = ?
                        """, (Date(submit_time), a.paper_id, a.round))
                        @info "File request arrived! ✅"
                    end
                    return a
                end
            catch e
                @warn "Error updating status for $(a.paper_id): $e"
            end
        end
    else
        @info "No file request arrived ❌"
    end

    return Dict(:waiting => waiting, :arrived => arrived, :remindJO => df_reminders)
end


"""
    local_dropbox_files(dir)

List real submitted files in a local Dropbox folder, ignoring OS/sync noise
(dotfiles like `.DS_Store`). Returns an empty vector if `dir` doesn't exist.
"""
function local_dropbox_files(dir)
    isdir(dir) || return String[]
    filter(f -> !startswith(f, "."), readdir(dir))
end

"""
    monitor_file_requests_local()

Cross-check `monitor_file_requests`'s Dropbox-API-based arrival detection
against what is actually sitting in the local Dropbox folders. The API
check (`dbox_fr_arrived`) trusts Dropbox's own file-request submission
counter, which can read 0 even though files are present locally (request
closed/expired, author uploaded outside the file-request widget, API lag).
This walks `repl_package_path` on disk directly instead.

Returns a `Dict` with three buckets (all `DataFrame`s):
- `:agree_arrived` — API and local disk both see files
- `:local_only`     — disk has files but the API says nothing arrived
                       (the "lost notification" case — review, then call
                       `paper_submitted_manually(paper_id, round)`)
- `:agree_waiting`  — neither sees anything yet
"""
function monitor_file_requests_local()
    i = @chain db_df("papers") begin
        subset(:status => ByRow(.∈(Ref(["with_author","new_arrival"]))))
        select(:status, :paper_id)
        leftjoin(db_df("iterations"), on = [:paper_id])
        groupby(:paper_id)
        subset(:round => (x -> x .== maximum(x)))
        combine(identity)
    end

    agree_arrived = NamedTuple[]
    local_only = NamedTuple[]
    agree_waiting = NamedTuple[]

    @info "checking local Dropbox folders..."
    for r in eachrow(i)
        try
            println("  📂 $(r.paper_slug)")

            pkg_dir = string(ENV["JPE_DBOX_APPS"], r.repl_package_path)
            local_files = local_dropbox_files(pkg_dir)
            local_arrived = !isempty(local_files)

            api_arrived = try
                dbox_fr_arrived(dbox_token, r.file_request_id_pkg)["file_count"] > 0
            catch e
                @warn "Error checking API file request for $(r.paper_slug): $e"
                missing
            end

            row = (journal = r.journal, paper_id = r.paper_id, round = r.round,
                   slug = r.paper_slug, n_local_files = length(local_files),
                   local_path = pkg_dir)

            if local_arrived && api_arrived === true
                push!(agree_arrived, row)
            elseif local_arrived
                push!(local_only, row)
                @warn "📦 $(r.paper_slug) (round $(r.round)): files found locally but the Dropbox file-request counter shows nothing arrived — notification likely lost!"
            else
                push!(agree_waiting, row)
            end
        catch e
            @warn "Error checking local folder for $(r.paper_slug): $e"
        end
    end

    df_local_only = DataFrame(local_only)
    if nrow(df_local_only) > 0
        @warn "$(nrow(df_local_only)) paper(s) have files sitting locally that the Dropbox file-request API never registered. Review :local_only, then call paper_submitted_manually(paper_id, round) once confirmed."
    end

    return Dict(:agree_arrived => DataFrame(agree_arrived),
                :local_only => df_local_only,
                :agree_waiting => DataFrame(agree_waiting))
end


function paper_submitted_manually(id,round)
    update_paper_status(id, "with_author", "author_back_de") do con
        # Update iterations table with arrival date
        # submit_time = dbox_fr_submit_time(dbox_token, iter.file_request_path)
        submit_time = today()
        if !isnothing(submit_time)
            DBInterface.execute(con, """
            UPDATE iterations
            SET date_arrived_from_authors = ?
            WHERE paper_id = ? AND round = ?
            """, (Date(submit_time), id, round))
            @info "File request arrived! ✅"
        end
    end
end


function insert_package_doi!(paper_id,doi)
    p = db_filter_paper(paper_id)
    db_update_cell("papers","paper_id = $paper_id","doi","$doi")
end

function get_package_doi(paper_id)
    p = db_filter_paper(paper_id)
    p[1,:doi]
end


function insert_paper_doi!(paper_id,doi_paper)
    p = db_filter_paper(paper_id)
    db_update_cell("papers","paper_id = $paper_id","doi_paper","$doi_paper")
end

"""
    send_replicator_gift(paper_id::String, pdf_path::String; dry_run::Bool = true)

Send the replicator who did the successful round of replication on `paper_id`
a personal copy of the final published PDF as a thank-you gift, once the
package has a `doi_paper` on file. This step is not automated end-to-end: the
JPE site is paywalled behind a personal login, so `pdf_path` must already be a
locally downloaded copy (e.g. fetched manually or via claude-in-chrome with
the DE logged in) before calling this function.

Looks up the replicator from the successful round (`iterations.is_success ==
true`), uploads `pdf_path` to Dropbox under `/JPE-gifts/`, creates a
password-protected shared link, and creates (does not send) a Gmail draft
thanking them with the link and password. Only marks
`papers.replicator_gift_sent_at` once the draft is created, so re-running for
the same paper is a no-op — safe for a periodic review pass.

# Keyword arguments
- `dry_run::Bool=true`: when true (default), resolves the replicator and
  returns the plan without uploading, linking, drafting, or marking anything.
"""
function send_replicator_gift(paper_id::String, pdf_path::String; dry_run::Bool = true)
    p = db_filter_paper(paper_id)
    nrow(p) == 1 || error("Paper ID $paper_id not found or has multiple entries")
    p = p[1, :]

    ismissing(p.replicator_gift_sent_at) || error("gift already recorded as sent for $paper_id at $(p.replicator_gift_sent_at)")
    isfile(pdf_path) || error("no such file: $pdf_path")

    it = db_df("iterations")
    successful = filter(r -> r.paper_id == paper_id && r.is_success === true, it)
    isempty(successful) && error("no successful replication round found for $paper_id")
    replicator_email = successful[end, :replicator1]
    ismissing(replicator_email) && error("no replicator email recorded on the successful round for $paper_id")

    reps = read_replicators()
    rep_row = filter(r -> r.email == replicator_email, reps)
    first_name = isempty(rep_row) ? split(replicator_email, "@")[1] : rep_row[1, :name]

    dest_path = "/JPE-gifts/$(p.paper_slug).pdf"
    password = randstring(16)

    if dry_run
        @info "dry_run=true — would upload $pdf_path -> $dest_path, create a password link, and draft a thank-you email to $replicator_email ($first_name). Re-run with dry_run=false to execute."
        return (paper_id = paper_id, title = p.title, replicator_email = replicator_email, first_name = first_name, dest_path = dest_path)
    end

    dbox_upload_file(pdf_path, dest_path, dbox_token)
    link = dbox_create_password_link(dest_path, password, dbox_token)

    body = replicator_gift_email_body(first_name, p.title, link["url"], password)
    gmail_draft([author_email(replicator_email)], "A little JPE souvenir: the published version of \"$(p.title)\"", body, [])

    db_update_cell("papers", "paper_id = $paper_id", "replicator_gift_sent_at", Dates.now())

    @info "Gift drafted for $replicator_email — review and send the Gmail draft manually."
    (paper_id = paper_id, title = p.title, replicator_email = replicator_email, url = link["url"], password = password)
end

# create 
function make_test_package(pkg_root)
    preserve = joinpath(pkg_root,"preserve-docs")
    thirdparty = joinpath(pkg_root,"thirdparty")
    papers = joinpath(pkg_root,"paper-appendices")
    pkg_loc = joinpath(pkg_root,"replication-package")

    pkg_data = joinpath(pkg_loc,"data")
    pkg_code = joinpath(pkg_loc,"code")
    mkpath(pkg_data)
    mkpath(pkg_code)
    mkpath(preserve)
    mkpath(thirdparty)
    mkpath(papers)

    write(joinpath(preserve,"mydoc.txt"), randstring(1_000_000))
    write(joinpath(thirdparty,"myletter.txt"), randstring(1_000_000))
    write(joinpath(papers,"mypaper.txt"), randstring(1_000_000))


    # make a readme
    open(joinpath(pkg_loc,"README.md"), "w") do io
        println(io, 
        """
        # [TESTING] Replication Package 

        This readme is for my test replication package.

        There is not much to see here.

        Good night, and good luck.

        """
        )
    end

    # create a dataset
    N = 1000
    d = DataFrame(i = 1:N, y = rand(N), telephone = rand(N), lat = rand(N), income = rand(N))
    CSV.write(joinpath(pkg_data,"data.csv"),d)

    # some code
    test_file = joinpath(pkg_code, "test_script.R")
    open(test_file, "w") do io
        println(io, "# Analysis script")
        println(io, "data <- read.csv('file.csv')")
        println(io, "df\$first_name <- clean_text(df\$name)")
        println(io, "model <- lm(y ~ age + email + income)")
        println(io, "summary(model)")
    end

    return pkg_loc

end