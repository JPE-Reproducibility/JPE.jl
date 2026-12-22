"""
Reporting tools for the JPE database.

This module provides functions for generating reports from the JPE database,
including global statistics, paper-specific reports, replicator workload reports,
and time-in-status reports.
"""


"""
    global_report(; save_csv=false, csv_path=nothing)

Generate a global report of the JPE database, including:
- Count of unique papers
- Total iterations
- Tabulation of papers by status

# Arguments
- `save_csv::Bool=false`: Whether to save the report as a CSV file
- `csv_path::Union{String, Nothing}=nothing`: Path to save the CSV file (if save_csv is true)

# Returns
- A tuple of DataFrames containing the report data
"""
function global_report(; save_csv=false, csv_path=nothing)
    # Query database for papers
    papers = db_df("papers") 
    testcases = @chain papers begin
        dropmissing(:comments)
        subset(:comments => ByRow(==("[TEST]")))
    end
    papers_df = subset(papers, :paper_id => ByRow(∉(testcases.paper_id)))
    iterations_df = @chain db_df("iterations") begin
        subset(:paper_id => ByRow(∉(testcases.paper_id)))
    end
    
    # 1. Count of unique papers
    unique_papers = nrow(papers_df)
    
    # 2. Total iterations
    total_iterations = nrow(iterations_df)
    
    # 3. Papers by status
    status_counts = @chain papers_df begin
        @groupby(:status)
        @combine(:count = length(:status))
        @transform(:percentage = round.(:count / unique_papers * 100, digits=1))
        @orderby(:count, rev=true)
    end
    
    # Create summary DataFrame
    summary_df = DataFrame(
        Metric = ["Unique Papers", "Total Iterations"],
        Value = [unique_papers, total_iterations]
    )
    
    # Print the reports with PrettyTables
    println("\n=== JPE Global Report ===\n")
    
    # Print summary
    pretty_table(summary_df; header=["Metric", "Value"], alignment=[:l, :r])
    
    println("\n--- Papers by Status ---\n")
    
    # Print status counts
    pretty_table(status_counts; 
                header=["Status", "Count", "Percentage (%)"], 
                alignment=[:l, :r, :r])
    
    # Optionally save as CSV
    if save_csv
        if isnothing(csv_path)
            csv_path = "jpe_global_report_$(Dates.format(today(), "yyyy-mm-dd")).csv"
        end
        
        # Save summary
        CSV.write(replace(csv_path, ".csv" => "_summary.csv"), summary_df)
        
        # Save status counts
        CSV.write(replace(csv_path, ".csv" => "_status.csv"), status_counts)
        
        println("\nReport saved to $(replace(csv_path, ".csv" => "_summary.csv")) and $(replace(csv_path, ".csv" => "_status.csv"))")
    end
    
    return (summary=summary_df, status=status_counts)
end

"""
    paper_report(paperID; save_csv=false, csv_path=nothing)

Generate a report for a specific paper, including:
- Paper details (ID, title, authors)
- Current status
- Days in current status
- Actor responsible for next action
- Timeline of status changes

# Arguments
- `paperID::String`: The ID of the paper to report on
- `save_csv::Bool=false`: Whether to save the report as a CSV file
- `csv_path::Union{String, Nothing}=nothing`: Path to save the CSV file (if save_csv is true)

# Returns
- A tuple of DataFrames containing the report data
"""
function paper_report(paperID; save_csv=false, csv_path=nothing)
    # Query database for paper
    paper_df = db_filter_paper(paperID)
    
    if nrow(paper_df) == 0
        println("Paper ID $paperID not found in database.")
        return nothing
    end
    
    paper = paper_df[1, :]
    
    # Get iterations for this paper
    iterations_df = with_db() do con
        DataFrame(DBInterface.execute(con, """
            SELECT * FROM iterations
            WHERE paper_id = ?
            ORDER BY round
        """, (paperID,)))
    end
    
    # Calculate days in current status
    days_in_status = calculate_days_in_status(paper)

    # Determine actor responsible for next action
    responsible_actor = determine_actor(paper.status)

    # Total replicator hours across all iterations
    total_hours = paper_total_hours(paperID)

    # Create paper details DataFrame
    details_df = DataFrame(
        Field = ["Paper ID", "Title", "Authors", "Journal", "Current Status",
                "Days in Current Status", "Responsible Actor", "Current Round",
                "Total Replicator Hours"],
        Value = [paper.paper_id, paper.title,
                "$(paper.firstname_of_author) $(paper.surname_of_author)",
                paper.journal, paper.status, days_in_status,
                responsible_actor, paper.round, total_hours]
    )
    
    # Create timeline DataFrame
    timeline_df = create_timeline(iterations_df)
    # return timeline_df
    
    # Print the reports with PrettyTables
    println("\n=== Paper Report: $(paper.paper_id) ===\n")
    
    # Print paper details
    pretty_table(details_df; header=["Field", "Value"], alignment=[:l, :l])
    
    println("\n--- Timeline ---\n")
    
    # Print timeline
    if nrow(timeline_df) > 0
        pretty_table(timeline_df; 
                    header=["Date", "Event", "Details"], 
                    alignment=[:l, :l, :l])

        println()
        if (paper.status == "acceptable_package") | (paper.status == "published")
            println("Total Time initial contact until acceptance:")

            accept_date = @chain timeline_df begin
                subset(:Details => ByRow(==("Decision: accept")))
                _.Date
            end
            tottime = accept_date - paper.first_arrival_date
            println(tottime[1])
        else
            println("Total Time taken until today:")
            println(Dates.today() - paper.first_arrival_date)

        end

    else
        println("No timeline events found for this paper.")
    end
    
    # Optionally save as CSV
    if save_csv
        if isnothing(csv_path)
            csv_path = "jpe_paper_report_$(paperID)_$(Dates.format(today(), "yyyy-mm-dd")).csv"
        end
        
        # Save details
        CSV.write(replace(csv_path, ".csv" => "_details.csv"), details_df)
        
        # Save timeline
        if nrow(timeline_df) > 0
            CSV.write(replace(csv_path, ".csv" => "_timeline.csv"), timeline_df)
        end
        
        println("\nReport saved to $(replace(csv_path, ".csv" => "_details.csv")) and $(replace(csv_path, ".csv" => "_timeline.csv"))")
    end
    
    return (details=details_df, timeline=timeline_df)
end

"""
    replicator_workload_report(; save_csv=false, csv_path=nothing, update_gsheet=false)

Generate a report of replicator workloads, including:
- Replicator name/email
- Number of papers assigned
- List of paper IDs with their statuses

# Arguments
- `save_csv::Bool=false`: Whether to save the report as a CSV file
- `csv_path::Union{String, Nothing}=nothing`: Path to save the CSV file (if save_csv is true)
- `update_gsheet::Bool=false`: Whether to update the Google Sheet with replicator workloads

# Returns
- A DataFrame containing the report data
"""
function replicator_workload_report(; save_csv=false, csv_path=nothing, update_gsheet=false)
    # Query database for papers assigned to replicators
    iterations_df = with_db() do con
        DataFrame(DBInterface.execute(con, """
            SELECT i.*, p.status
            FROM iterations i
            JOIN papers p ON i.paper_id = p.paper_id AND i.round = p.round
            WHERE i.replicator1 IS NOT NULL OR i.replicator2 IS NOT NULL
        """))
    end
    
    # Get current replicators
    replicators_df = read_replicators()
    
    # Calculate workload for each replicator
    workload_df = calculate_replicator_workload(iterations_df, replicators_df)
    
    # Print the report with PrettyTables
    println("\n=== Replicator Workload Report ===\n")
    
    pretty_table(workload_df; 
                header=["Name", "Email", "Current Workload", "Papers"], 
                alignment=[:l, :l, :r, :l])
    
    # Optionally save as CSV
    if save_csv
        if isnothing(csv_path)
            csv_path = "jpe_replicator_workload_$(Dates.format(today(), "yyyy-mm-dd")).csv"
        end
        
        CSV.write(csv_path, workload_df)
        
        println("\nReport saved to $csv_path")
    end
    
    # Optionally update Google Sheet
    if update_gsheet
        update_replicator_workload_gsheet(workload_df)
    end
    
    return workload_df
end

"""
    update_replicator_workload_gsheet(workload_df)

Update the replicator workload in the Google Sheet.

# Arguments
- `workload_df::DataFrame`: DataFrame containing replicator workload data

"""
function update_replicator_workload_gsheet(workload_df)
    # Authenticate with Google Sheets
    gs4_auth()
    
    gs4_write_replicator_load(workload_df)
    
end

"""
    time_in_status_report(; save_csv=false, csv_path=nothing)

Generate a report of the average time papers spend in each status.

# Arguments
- `save_csv::Bool=false`: Whether to save the report as a CSV file
- `csv_path::Union{String, Nothing}=nothing`: Path to save the CSV file (if save_csv is true)

# Returns
- A DataFrame containing the report data
"""
function time_in_status_report(; save_csv=false, csv_path=nothing)
    # Query database for papers and iterations
    papers_df = db_df("papers")
    iterations_df = db_df("iterations")
    
    # Calculate time in each status for all papers
    status_times_df = calculate_time_in_status(papers_df, iterations_df)
    
    # Print the report with PrettyTables
    println("\n=== Time in Status Report ===\n")
    
    pretty_table(status_times_df; 
                header=["Status", "Average Days", "Minimum Days", "Maximum Days", "Papers in Status"], 
                alignment=[:l, :r, :r, :r, :r])
    
    # Optionally save as CSV
    if save_csv
        if isnothing(csv_path)
            csv_path = "jpe_time_in_status_$(Dates.format(today(), "yyyy-mm-dd")).csv"
        end
        
        CSV.write(csv_path, status_times_df)
        
        println("\nReport saved to $csv_path")
    end
    
    return status_times_df
end

# Helper functions

"""
    calculate_days_in_status(paper)

Calculate the number of days a paper has been in its current status.

# Arguments
- `paper`: A NamedTuple or DataFrame row representing a paper

# Returns
- The number of days the paper has been in its current status
"""
function calculate_days_in_status(paper)
    status = paper.status
    
    # Determine the date the paper entered its current status
    date_entered = missing
    
    if status == "new_arrival"
        date_entered = paper.first_arrival_date
    elseif status == "with_author"
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_with_authors
                FROM iterations
                WHERE paper_id = ? AND round = ?
            """, (paper.paper_id, paper.round)))
        end
        
        if nrow(iter) > 0 && !ismissing(iter[1, :date_with_authors])
            date_entered = iter[1, :date_with_authors]
        end
    elseif status == "author_back_de"
        # Query iterations table for date_arrived_from_authors
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_arrived_from_authors
                FROM iterations
                WHERE paper_id = ? AND round = ?
            """, (paper.paper_id, paper.round)))
        end
        
        if nrow(iter) > 0 && !ismissing(iter[1, :date_arrived_from_authors])
            date_entered = iter[1, :date_arrived_from_authors]
        end
    elseif status == "preprocessed"
        # Query iterations table for date_preprocessed
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_preprocessed
                FROM iterations
                WHERE paper_id = ? AND round = ?
            """, (paper.paper_id, paper.round)))
        end

        if nrow(iter) > 0 && !ismissing(iter[1, :date_preprocessed])
            date_entered = iter[1, :date_preprocessed]
        end
    elseif status == "with_replicator"
        # Query iterations table for date_assigned_repl
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_assigned_repl
                FROM iterations
                WHERE paper_id = ? AND round = ?
            """, (paper.paper_id, paper.round)))
        end
        
        if nrow(iter) > 0 && !ismissing(iter[1, :date_assigned_repl])
            date_entered = iter[1, :date_assigned_repl]
        end
    elseif status == "replicator_back_de"
        # Query iterations table for date_completed_repl
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_completed_repl
                FROM iterations
                WHERE paper_id = ? AND round = ?
            """, (paper.paper_id, paper.round)))
        end
        
        if nrow(iter) > 0 && !ismissing(iter[1, :date_completed_repl])
            date_entered = iter[1, :date_completed_repl]
        end
    elseif status == "acceptable_package"
        # Query iterations table for date_decision_de
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_decision_de
                FROM iterations
                WHERE paper_id = ? AND round = ?
            """, (paper.paper_id, paper.round)))
        end
        
        if nrow(iter) > 0 && !ismissing(iter[1, :date_decision_de])
            date_entered = iter[1, :date_decision_de]
        end
    elseif status == "published_package"
        # Query iterations table for date_published
        iter = with_db() do con
            DataFrame(DBInterface.execute(con, """
                SELECT date_published
                FROM papers
                WHERE paper_id = ? 
            """, (paper.paper_id, )))
        end
        
        if nrow(iter) > 0 && !ismissing(iter[1, :date_published])
            date_entered = iter[1, :date_published]
        end
    end
    
    # Calculate days in status
    if !ismissing(date_entered)
        return Dates.value(today() - date_entered)
    else
        return missing
    end
end

"""
    determine_actor(status)

Determine the actor responsible for the next action based on the paper's status.

# Arguments
- `status::String`: The current status of the paper

# Returns
- A string indicating the responsible actor
"""
function determine_actor(status)
    if status == "new_arrival"
        return "Data Editor"
    elseif status == "with_author"
        return "Author"
    elseif status == "author_back_de"
        return "Data Editor"
    elseif status == "preprocessed"
        return "Data Editor"
    elseif status == "with_replicator"
        return "Replicator"
    elseif status == "replicator_back_de"
        return "Data Editor"
    elseif status == "acceptable_package"
        return "Journal Office"
    elseif status == "published_package"
        return "None (Completed)"
    else
        return "Unknown"
    end
end

"""
    create_timeline(iterations_df)

Create a timeline of events for a paper based on its iterations.

# Arguments
- `iterations_df::DataFrame`: DataFrame containing iterations data for a paper

# Returns
- A DataFrame representing the timeline of events
"""
function create_timeline(iterations_df)
    timeline = DataFrame(Date = Date[], Event = String[], Details = String[])
    
    for iter in eachrow(iterations_df)
        # First arrival
        if !ismissing(iter.first_arrival_date)
            push!(timeline, (iter.first_arrival_date, "Paper Arrived", "Round $(iter.round)"))
        end
        
        # Sent to author
        if !ismissing(iter.date_with_authors)
            push!(timeline, (iter.date_with_authors, "Sent to Author", "Round $(iter.round)"))
        end
        
        # Received from author
        if !ismissing(iter.date_arrived_from_authors)
            push!(timeline, (iter.date_arrived_from_authors, "Received from Author", "Round $(iter.round)"))
        end
        
        # Assigned to replicator
        if !ismissing(iter.date_assigned_repl)
            repl_details = "Assigned to $(iter.replicator1)"
            if !ismissing(iter.replicator2)
                repl_details *= " and $(iter.replicator2)"
            end
            push!(timeline, (iter.date_assigned_repl, "Assigned to Replicator", repl_details))
        end
        
        # Completed by replicator
        if !ismissing(iter.date_completed_repl)
            success_str = ismissing(iter.is_success) ? "Unknown" : (iter.is_success ? "Success" : "Failure")
            push!(timeline, (iter.date_completed_repl, "Completed by Replicator", "Result: $success_str"))
        end
        
        # Decision by Data Editor
        if !ismissing(iter.date_decision_de)
            decision = ismissing(iter.decision_de) ? "Unknown" : iter.decision_de
            push!(timeline, (iter.date_decision_de, "Decision by Data Editor", "Decision: $decision"))
        end
        
        # Published
        if hasproperty(iter, :date_published) && !ismissing(iter.date_published)
            push!(timeline, (iter.date_published, "Package Published", ""))
        end
    end
    
    # Sort by date
    sort!(timeline, :Date)
    
    return timeline
end

"""
    calculate_replicator_workload(iterations_df, replicators_df)

Calculate the workload for each replicator.

# Arguments
- `iterations_df::DataFrame`: DataFrame containing iterations data
- `replicators_df::DataFrame`: DataFrame containing replicator data

# Returns
- A DataFrame containing replicator workload data
"""
function calculate_replicator_workload(iterations_df, replicators_df)
    # Filter for papers currently with replicators
    current_papers = @chain iterations_df begin
        @subset(:status .== "with_replicator")
    end
    
    # Create a DataFrame to store workload data
    workload_df = DataFrame(
        name = String[],
        email = String[],
        current_workload = Int[],
        papers = String[]
    )
    
    # Calculate workload for each replicator
    for replicator in eachrow(replicators_df)
        # Find papers assigned to this replicator
        replicator_papers1 = @chain current_papers begin
            @subset(:replicator1 .== replicator.email, :status .== "with_replicator")
            select(:paper_id, :round, :status)
        end
        
        replicator_papers2 = @chain current_papers begin
            @subset(:replicator2 .== replicator.email, :status .== "with_replicator")
            select(:paper_id, :round, :status)
        end
        
        # Combine papers from replicator1 and replicator2
        replicator_papers = vcat(replicator_papers1, replicator_papers2)
        
        # Remove duplicates (in case a replicator is both replicator1 and replicator2 for the same paper)
        unique!(replicator_papers, [:paper_id, :round])
        
        # Create a string representation of the papers
        papers_str = join(["$(p.paper_id) (R$(p.round))" for p in eachrow(replicator_papers)], ", ")
        
        # Add to workload DataFrame
        push!(workload_df, (
            name = replicator.name,
            email = replicator.email,
            current_workload = nrow(replicator_papers),
            papers = papers_str
        ))
    end
    
    return workload_df
end

"""
    calculate_time_in_status(papers_df, iterations_df)

Calculate the average, minimum, and maximum time papers spend in each status.

# Arguments
- `papers_df::DataFrame`: DataFrame containing papers data
- `iterations_df::DataFrame`: DataFrame containing iterations data

# Returns
- A DataFrame containing time-in-status data
"""
function calculate_time_in_status(papers_df)
    # Create a DataFrame to store time-in-status data
    statuses = db_statuses()
    n = length(statuses)
    status_times_df = DataFrame(
        status = statuses,
        avg_days = Vector{Union{Missing, Float64}}(missing, n),
        min_days = Vector{Union{Missing, Int}}(missing, n),
        max_days = Vector{Union{Missing, Int}}(missing, n),
        papers_count = zeros(Int, n)
    )
    
    # Calculate time in status for each status
    for status in db_statuses()
        # Filter papers in this status
        status_papers = @chain papers_df begin
            @subset(:status .== status)
        end
        
        # Calculate days in status for each paper
        days_in_status = Int[]
        for paper in eachrow(status_papers)
            days = calculate_days_in_status(paper)
            if !ismissing(days)
                push!(days_in_status, days)
            end
        end
        
        # Calculate statistics
        avg_days = isempty(days_in_status) ? missing : mean(days_in_status)
        min_days = isempty(days_in_status) ? missing : minimum(days_in_status)
        max_days = isempty(days_in_status) ? missing : maximum(days_in_status)
        
        # Update status_times_df
        idx = findfirst(status_times_df.status .== status)
        if !isnothing(idx)
            status_times_df[idx, :avg_days] = avg_days
            status_times_df[idx, :min_days] = min_days
            status_times_df[idx, :max_days] = max_days
            status_times_df[idx, :papers_count] = nrow(status_papers)
        end
    end
    
    return status_times_df
end

"""
    save_report_as_csv(df, path)

Save a DataFrame as a CSV file.

# Arguments
- `df::DataFrame`: The DataFrame to save
- `path::String`: The path to save the CSV file

# Returns
- The path to the saved CSV file
"""
function save_report_as_csv(df, path)
    CSV.write(path, df)
    return path
end

function status_report()
    @chain db_df("papers") begin
        groupby(:status)
        combine(:paper_slug)
    end
end


"total replicator hours logged for a paper, summed across all iterations/rounds"
function paper_total_hours(paperID)
    live = @chain db_df("iterations") begin
        subset(:paper_id => ByRow(==(paperID)))
        transform([:hours1, :hours2] .=> ByRow(passmissing(Float64)) .=> [:hours1, :hours2])
        transform([:hours1, :hours2] => ByRow((h1, h2) -> coalesce(h1, 0.0) + coalesce(h2, 0.0)) => :hours)
        _.hours
        sum
    end
    live + paper_prior_hours(paperID)
end

"hours of replaced replicators archived for `paperID` (see `archive_replicator_hours!`)"
function paper_prior_hours(paperID)
    p = _prior_replicator_hours()
    nrow(p) == 0 ? 0.0 : sum(p[p.paper_id .== paperID, :hours]; init = 0.0)
end

"get hours worked by replicator"
function replicator_hours_worked()
    x1 = @chain db_df("iterations") begin
        # get all completed iterations
        subset(:date_completed_repl => ByRow(x -> !ismissing(x) ))
        # make a case id
        transform([:journal,:paper_slug, :round] => ByRow((x,y,z) -> get_case_id(x,y,z, fpath = false)) => :case_id)
        transform([:date_assigned_repl, :date_completed_repl] => ByRow((x,y) -> y - x) => :days_taken )
        # hours1/hours2 come back from DuckDB's NUMERIC type as FixedPointDecimals.FixedDecimal,
        # which RCall can't convert (sexpclass has no method for it) - normalize to Float64 here
        # so nothing downstream (billing, budget tables, R writes) has to deal with it.
        transform([:hours1, :hours2] .=> ByRow(passmissing(Float64)) .=> [:hours1, :hours2])
        # take care of 2-replicator cases
        select(:date_completed_repl, :days_taken, :replicator1, :replicator2, :hours1, :hours2, :case_id, :comments,
               :paper_id, :round, :billed_at, :billed_period)
    end
    x2 = @chain x1 begin
        dropmissing([:replicator2, :hours2])
        select(:date_completed_repl, :days_taken, :case_id, :comments, :paper_id, :round, :billed_at, :billed_period,
               :hours2 => :hours, :replicator2 => :replicator)
    end
    select!(x1, :date_completed_repl, :days_taken, :replicator1 => :replicator, :hours1 => :hours, :case_id, :comments,
            :paper_id, :round, :billed_at, :billed_period)

    append!(x1, x2)
    x1.source .= "iterations"

    # hours of replicators who were replaced via reassign_replicator()
    x3 = _prior_replicator_hours()
    nrow(x3) > 0 && append!(x1, x3)
    x1
end

"hours archived by `reassign_replicator` (see `replicator_hours_prior`), shaped like `replicator_hours_worked()` rows"
function _prior_replicator_hours()
    p = robust_db_operation() do con
        db_ensure_prior_hours_table!(con)
        DataFrame(DBInterface.execute(con, """
            SELECT p.paper_id, p.round, p.replicator, p.hours, p.date_assigned_repl,
                   p.date_completed_repl, p.comments, p.billed_at, p.billed_period, i.journal, i.paper_slug
            FROM replicator_hours_prior p
            JOIN iterations i ON i.paper_id = p.paper_id AND i.round = p.round
        """))
    end
    nrow(p) == 0 && return DataFrame()
    transform!(p, :hours => ByRow(passmissing(Float64)) => :hours)
    transform!(p, [:journal, :paper_slug, :round] => ByRow((x,y,z) -> get_case_id(x,y,z, fpath = false)) => :case_id)
    transform!(p, [:date_assigned_repl, :date_completed_repl] => ByRow((x,y) -> y - x) => :days_taken)
    p.source .= "prior"
    select(p, :date_completed_repl, :days_taken, :replicator, :hours, :case_id, :comments,
           :paper_id, :round, :billed_at, :billed_period, :source)
end

# TODO use github username as unique identifier because emails change over time.
"hours worked by replicator/quarter, with [TEST] entries capped at test_max_hours; shared by replicator_billing() and quarterly_budget_table() so they never diverge"
function _replicator_hours_summary(; test_max_hours = 1.5, rate = 25.0, EUR2USD = 1.1765)
    rateUSD = rate * EUR2USD
    h = replicator_hours_worked()

    # for test case, pay max test_max_hours
    h.hours .= ifelse.((.!ismissing.(h.comments)) .& (h.comments .== "[TEST]"), min.(h.hours,test_max_hours), h.hours)

    disallowmissing!(h,:date_completed_repl)
    transform!(h, :date_completed_repl => (x -> string.(year.(x),"-Q",quarterofyear.(x))) => :quarter)

    # aggregate by replicator and quarter
    h_summary = @chain h begin
        groupby([:replicator,:quarter])
        combine(:case_id => (x -> [[x...]]) => :case_id, :hours => sum => :hours)
        subset(:replicator => ByRow(x -> !contains(x, "florian.oswald")))
    end

    h_summary.pay_EUR = h_summary.hours .* rate
    h_summary.pay_USD = h_summary.hours .* rateUSD

    h, h_summary
end

"start/end Date bounds (inclusive) for a calendar-quarter label like \"2026-Q3\""
function quarter_bounds(q::AbstractString)
    y, qn = split(q, "-Q")
    y = parse(Int, y); qn = parse(Int, qn)
    m0 = 3 * (qn - 1) + 1
    Date(y, m0, 1), lastdayofmonth(Date(y, m0 + 2, 1))
end

"rows of `h` (as returned by replicator_hours_worked/_replicator_hours_summary) due to be billed now: date_completed_repl in [period_start, period_end], excluding already-billed rows unless force_rebill=true"
function _billable_hours(h::AbstractDataFrame, period_start::Date, period_end::Date; force_rebill::Bool = false)
    billable = subset(h, :date_completed_repl => ByRow(d -> period_start <= d <= period_end))
    force_rebill || subset!(billable, :billed_at => ByRow(ismissing))
    billable
end

"""
    replicator_billing(; ...)

Send/record invoices for hours with `date_completed_repl` in `[period_start, period_end]`
(default: the calendar quarter bounds of `current`, itself defaulting to today's quarter).

Iterations already billed (non-missing `billed_at`) are skipped unless `force_rebill=true` —
this makes reruns for the same period idempotent instead of double-invoicing. Set `confirm=false`
to skip the interactive Yes/No prompt (e.g. for tests or scripted runs).

With `invoices=true` (default) each replicator also gets a pre-filled invoice
(a Quarto .qmd plus a preview PDF, see [`replicator_invoice`](@ref)) written to `invoice_dir` (default
`Dropbox/JPE/invoices/replicators/<current>`) and attached to the email; they
only add their address and render it. Written in dry runs too, so you can inspect them.

Passing an explicit `period_start`/`period_end` decouples invoicing from calendar quarters
entirely — use this to split a quarter into two billing runs (an early cutoff, and a rollover
run for the remaining days merged into the next period).
"""
function replicator_billing(; test_max_hours = 1.5, rate = 25.0, email = false, write_gs = false,
                              EUR2USD = 1.1765, email_repl_subset = nothing,
                              current::Union{Nothing,AbstractString} = nothing,
                              period_start::Union{Nothing,Date} = nothing,
                              period_end::Union{Nothing,Date} = nothing,
                              force_rebill::Bool = false,
                              confirm::Bool = true,
                              invoices::Bool = true,
                              invoice_dir::Union{Nothing,AbstractString} = nothing)

    rateUSD = rate * EUR2USD
    h, h_summary = _replicator_hours_summary(; test_max_hours, rate, EUR2USD)
    replicators_df = read_replicators()

    isnothing(current) && (current = string(year(today()), "-Q", quarterofyear(today())))
    if isnothing(period_start) || isnothing(period_end)
        period_start, period_end = quarter_bounds(current)
    end

    println("billing \"$current\": hours with date_completed_repl in [$period_start, $period_end]")
    force_rebill || println("already-billed iterations are skipped (pass force_rebill=true to override)")

    if confirm
        println("correct? if not, abort and re-call with explicit period_start/period_end/current")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option (Yes)
        if request(yes_no_menu) != 1
            println("aborted")
            return nothing
        end
    end

    # emailing setup: recipients
    if !isnothing(email_repl_subset)
        subset!(h, :replicator => ByRow(occursin(email_repl_subset)))
    end

    billable = _billable_hours(h, period_start, period_end; force_rebill)

    h_repl = groupby(billable, :replicator)

    for g in h_repl
        # update wrong email addresses
        search_email = if g.replicator[1] == "huiyann@ucsb.edu"
            "foohuiyann@gmail.com"
        else
            g.replicator[1]
        end
        r = subset(replicators_df, :email => ByRow(==(search_email)))
        (sheet_row, col_idx,next_invoice_num) = replicator_next_invoice(replicators_df,r.email[1])

        invoice_table = select(g, Not([:replicator, :paper_id, :round, :billed_at, :billed_period, :source]))
        attachments = String[]
        if invoices
            fullname = strip(string(r.name[1], " ", coalesce(r.surname[1], "")))
            push!(attachments, replicator_invoice(; outdir = something(invoice_dir, joinpath(REPLICATOR_INVOICE_DIR, current)),
                fullname, email = r.email[1], invoice_number = next_invoice_num, date = today(),
                period_start, period_end, jobs = g, rate, EUR2USD))
            println("invoice: ", attachments[end])
        end
        gmail_send_invoice(r.name[1],r.email[1],invoice_table, test_max_hours,rate,EUR2USD,next_invoice_num,send = email, attachments = attachments)
        # updated invoice field + mark billed
        if email
            replicator_write_invoice(sheet_row,col_idx,string("INV-",next_invoice_num))
            for row in eachrow(g)
                if row.source == "prior"
                    db_mark_prior_billed!(row.paper_id, row.round, row.replicator, current)
                else
                    db_mark_billed!(row.paper_id, row.round, current)
                end
            end
        end
    end

    x = @chain billable begin
        groupby(:replicator)
        combine(:case_id => (v -> length(v)) => :num_jobs, :hours => sum => :hours)
    end
    x.pay_EUR = x.hours .* rate
    x.pay_USD = x.hours .* rateUSD
    sort!(x, :replicator)

    println()
    println("budget report for $current [$period_start, $period_end]:")
    b = combine(x, :hours => sum => :hours, :num_jobs => sum => :num_jobs,
                   :pay_EUR => sum => :cost_EUR, :pay_USD => sum => :cost_USD)

    pretty_table(b)

    if write_gs
        R"""
        id = $(gs_replicator_billing())
        df = $(x)
        googlesheets4::write_sheet(
            data = df,
            ss = id,
            sheet = $("billing-" * current)
        )
        df2 = $(b)
        googlesheets4::write_sheet(
            data = df2,
            ss = id,
            sheet = $("totals-" * current)
        )
        """

    end

    h_repl, x
end

function quarterly_budget_table(; test_max_hours = 1.5, rate = 25.0, EUR2USD = 1.1765)
    h, h_summary = _replicator_hours_summary(; test_max_hours, rate, EUR2USD)
    x = select(h_summary, :replicator, :quarter,
               :case_id => ByRow(x -> length(x)) => :num_jobs,
               :hours, :pay_EUR, :pay_USD)
    sort!(x, [:quarter, :replicator])
    b = combine(groupby(x, :quarter),
        :hours => sum => :hours,
        :num_jobs => sum => :num_jobs,
        :pay_EUR => sum => :cost_EUR,
        :pay_USD => sum => :cost_USD)
    pretty_table(b)
    b
end

"""
    replicator_next_invoice(df, email) -> (sheet_row, col_idx, next_invoice)

Next invoice number for `email` from the replicators sheet `df`. Numbers look
like `INV-PPPCCCC`: a 3-digit per-replicator prefix `PPP` and a 4-digit counter.
A replicator with no invoice yet (empty cell, e.g. a new hire) starts a new
series at the highest prefix in use + 1, counter 0001. The new number is also
written into `df` (in memory) so a second new replicator billed in the same
run gets the following prefix instead of the same one.
"""
function replicator_next_invoice(df, email)
    # Find the row in the dt
    row_idx = findfirst(==(email), df.email)
    col_idx = findfirst(==("invoice"), names(df))

    if isnothing(row_idx)
        error("Name not found")
    end
    # Calculate the actual sheet row (accounting for header)
    sheet_row = row_idx + 1

    inv = df[row_idx, :invoice]
    next_invoice = if ismissing(inv) || isempty(strip(inv))
        used = [parse(Int, split(x, "-")[2]) ÷ 10_000 for x in df.invoice if !ismissing(x) && !isempty(strip(x))]
        isempty(used) && error("no existing invoice numbers to derive a prefix for $email from")
        (maximum(used) + 1) * 10_000 + 1
    else
        parse(Int, split(inv, "-")[2]) + 1
    end
    df[row_idx, :invoice] = string("INV-", next_invoice)
    (sheet_row, col_idx, next_invoice)
end

function replicator_write_invoice(sheet_row,col_idx,next_invoice)
    R"""
    id = $(gs_replicators_id())
    googlesheets4::range_write(
    ss = id,
    sheet = "confirmed",
    data = data.frame(x = $next_invoice),
    range = cellranger::cell_limits(ul = c($sheet_row, $col_idx), lr = c($sheet_row, $col_idx)),
    col_names = FALSE,
    reformat = FALSE
    )
    """
end



"""
which (team of) replicator(s) is working on which package and for how many days?
"""
function replicator_assignments(;update_gs = true)
    r = @chain db_filter_status("with_replicator") begin
        dropmissing(:status, )
        select(:paper_id,:status, :round)
        leftjoin(db_df("iterations"), on = [:paper_id, :round])
        select(:paper_slug, :round, :replicator1, :replicator2,:date_assigned_repl, :date_assigned_repl => (x -> Dates.today() .- x) => :days_with_repl)
    end

    if all(ismissing.(r.replicator2))
        select!(r, Not(:replicator2))
    end

    if update_gs      
        rr = copy(r)
        # rr.days_with_repl .= Dates.value.(rr.days_with_repl)
        allowmissing!(rr)
        select!(rr,Not(:days_with_repl))

        n = nrow(rr)
        maxrows = 50
        append!(rr, DataFrame([fill(missing,maxrows - n) for _ in 1:ncol(rr)], names(rr)))
        # rr.days_with_repl .= "=ARRAYFORMULA(IF(E2:E$(maxrows)=\"\",\"\",TODAY()-E2:E$(maxrows)))"

        formula_str = [string.("=IF(ISBLANK(D", collect(2:maxrows), "),\"\",TODAY()-D",collect(2:maxrows), ")")...,""]
        range_str = "E2:E$(maxrows)"

        R"""
        id = $(gs_replicators_id())
        df = $(rr)
        googlesheets4::range_clear(ss = id,sheet = "assigment-tracker", range = $(range_str))
        df$days_with_repl = googlesheets4::gs4_formula($(formula_str))
        googlesheets4::write_sheet(
            data = df,
            ss = id,
            sheet = "assigment-tracker"
        )
        """

        # R"""
        # id = $(gs_replicators_id())
        # df = $(rr)
        # googlesheets4::range_clear(ss = id,sheet = "assigment-tracker", range = "F2:F$(maxrows)")

        # df[["days_with_repl"]] = googlesheets4::gs4_formula("=ARRAYFORMULA(IF(E2:E$(maxrows)=\"\",\"\",TODAY()-E2:E$(maxrows)))")
        # googlesheets4::write_sheet(
        #     data = df,
        #     ss = id,
        #     sheet = "assigment-tracker"
        # )
        # """
    end
    r
end

"status table for all papers"
function ps()

    p = db_df("papers")

    x = DataFrame(paper_id = String[], days_in_status = Union{Missing,Int}[])
    for r in eachrow(p)
        push!(x, (r.paper_id, calculate_days_in_status(r)))
    end
    it = select(db_df("iterations"), :paper_id, :round, :replicator1 => :replicator_email, :refine_status)
    it_prev = select(db_df("iterations"), :paper_id, :round => (r -> r .+ 1) => :round, :replicator1 => :replicator_email_prev)
    df = @chain p begin
        subset(:comments => ByRow(x -> (ismissing(x) | (x !=("[TEST]")))))
        groupby(:status)
        combine(:paper_slug,:paper_id, :round, :is_confidential)
        select(:status => (x -> categorical(x, levels = db_statuses())) => :status,:paper_slug,:round, :paper_id, :is_confidential)
        leftjoin(x, on = :paper_id)
        leftjoin(it, on = [:paper_id, :round])
        leftjoin(it_prev, on = [:paper_id, :round])
        transform([:status, :replicator_email, :replicator_email_prev] => ByRow((s, e, ep) -> (ismissing(e) && s == "with_author") ? ep : e) => :replicator_email)
        select(:status, :paper_slug, :round, :days_in_status, :is_confidential, :replicator_email, :refine_status)
        # sort( :days_in_status, rev = true)
    end
    sort!(df, [:status, :days_in_status], rev = [false,true])
    # return df
    

    # days = 
    # Define highlighters - no Crayons needed!
    highlighters = (
        Highlighter(f = (data, i, j) -> !ismissing(data[i, 4]) && data[i, 4] <= 3 && !(data[i,1] in(["acceptable_package","published_package"])), 
                    crayon = Crayon(background = :light_green)),
        Highlighter(f = (data, i, j) -> !ismissing(data[i, 4]) && 3 < data[i, 4] <= 5 && !(data[i,1] in(["acceptable_package","published_package"])), 
                    crayon = Crayon(background = :green)),
        Highlighter(f = (data, i, j) -> !ismissing(data[i, 4]) && 5 < data[i, 4] <= 10 && !(data[i,1] in(["acceptable_package","published_package"])), 
                    crayon = Crayon(background = :light_yellow)),                    
        Highlighter(f = (data, i, j) -> !ismissing(data[i, 4]) && data[i, 4] > 10 && !(data[i,1] in(["acceptable_package","published_package"])), 
                    crayon = Crayon(background = :light_red)),
        Highlighter(f = (data, i, j) -> ismissing(data[i, 4]), 
                    crayon = Crayon(background = :white)),  # using :white instead of light_gray
        Highlighter(f = (data, i, j) -> data[i, 1] == "acceptable_package", 
                    crayon = Crayon(background = :default)),  # using :white instead of light_gray
        Highlighter(f = (data, i, j) -> data[i, 1] == "published_package", 
                    crayon = Crayon(background = :light_cyan))  
    )
    pretty_table(df, highlighters = highlighters, header = names(df))
    return df

end

# Function to determine color based on days
function get_color(days)
    if days <= 3
        return :light_green
    elseif days <= 5
        return :green
    elseif days <= 10
        return :yellow
    else
        return :light_red
    end
end

"""
which papers has every replicator ever worked on
and what's their status
"""
function replicator_history(; email = nothing)
    as_first = @chain db_df("iterations") begin
        dropmissing(:replicator1)
        groupby(:replicator1)
        combine(:paper_slug, :round, :date_assigned_repl, :date_completed_repl)
    end
    DataFrames.rename!(as_first, :replicator1 => :replicator)
    as_first.replicator_num .= 1
    as_second = @chain db_df("iterations") begin
    dropmissing(:replicator2)
    groupby(:replicator2)
    combine(:paper_slug, :round, :date_assigned_repl, :date_completed_repl)
    end
    DataFrames.rename!(as_second, :replicator2 => :replicator)
    as_second.replicator_num .= 2

    r = [as_first;  as_second]

    if !isnothing(email)
        subset!(r, :replicator => ByRow(==(email)))
    end
    r
end

function report_latest_iteration(paperID; round = nothing)

    x = if isnothing(round)
        db_latest_iteration(paperID)
    else
        db_filter_iteration(paperID,round)
    end

    select!(x,
        "paper_id","round","repl_comments","is_success","is_confidential","is_confidential_shared",
        "is_HPC","is_remote","replicator1","replicator2","hours1","hours2","software",
        "data_statement")

    disp = DataFrame(
        Column = names(x),
        Value = vec(Matrix(x))
    )

    disp.Value = wrap_text.(disp.Value)
    
    pretty_table(
        disp,
        linebreaks = true,
        alignment = [:r, :l] 
    )
end

function wrap_text(text, width=60)
    str = string(text)
    lines = String[]

    while length(str) > width
        # safe byte index of character at position width
        cut = nextind(str, 0, width)
        prefix = str[1:cut]
        break_pos = findlast(' ', prefix)

        if break_pos !== nothing
            push!(lines, str[1:prevind(str, break_pos)])
            str = lstrip(str[nextind(str, break_pos):end])
        else
            push!(lines, prefix * "-")
            str = str[nextind(str, cut):end]
        end
    end

    push!(lines, str)
    return join(lines, "\n")
end
