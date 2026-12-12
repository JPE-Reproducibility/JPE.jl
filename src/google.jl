# # use R googlesheets4 to work with google sheets

function gs4_auth()

    path = ENV["JPE_GOOGLE_KEY"]
    R"""
    googlesheets4::gs4_auth(email = "jpe.dataeditor@gmail.com")
    """
end

function gs4_browse()
    R"""
    d = googlesheets4::gs4_browse($(gs_arrivals_id()))
    """
end

function gs4_arrivals()
    R"""
    d = googlesheets4::read_sheet($(gs_arrivals_id()), sheet = 'new-arrivals' )
    """
    @rget d
    
end
function gs4_DAS()
    R"""
    d = googlesheets4::read_sheet($(gs_DAS_id()), sheet = 'new-arrivals' )
    """
    @rget d
    
end

function gs4_reports()
    R"""
    d = googlesheets4::read_sheet($(gs_reports_id()), sheet = 'reports' )
    """
    @rget d
    
end

function gs4_append_arrivals(d)
    R"""
    googlesheets4::sheet_append($(gs_arrivals_id()), data = d, sheet = 'recorded' )
    """
end

function gs4_mark_processed(d)



    R"""
    googlesheets4::range_delete($(gs_arrivals_id()), sheet = 'new-arrivals', range = "2:100" )
    """
end

function gs4_get_replicators()
    d = rcopy(R"""
    googlesheets4::read_sheet($(gs_replicators_id()), sheet = 'confirmed')
    """)
end

function gs4_write_replicator_load(d::DataFrame)
    d2 = select(d, :current_workload)
    
    R"""
    id = $(gs_replicators_id())
    googlesheets4::range_write(
        id,
        data = $(d2),
        sheet = "confirmed",
        range = "J1"  
    )
    """
end

function replicator_availability(; update = false)
    d = gs4_get_replicators()
    @chain d begin
        subset("can take +1 package" => ByRow(==("Yes")), skipmissing = true)
        select(:email,"current_workload")
    end
end
ar(; update = false) = replicator_availability(; update = update)





function activate(; user = "jpe")
    if user == "jpe"
        haskey(ENV, "JPE_GOOGLE_KEY") || error("No JPE_GOOGLE_KEY found in ENV")
        key = ENV["JPE_GOOGLE_KEY"]
    else 
        error("User not recognized")
    end 
    run(`gcloud auth activate-service-account --key-file $(ENV["JPE_GOOGLE_KEY"])`)
end


function printwalkdir(path)
    for (root,dirs,files) in walkdir(path)
        for dir in dirs
            println("Directories in $root")
            println(joinpath(root,dir))
        end
        println("Files in $root")
        for file in files
            println(joinpath(root, file)) # path to files
        end
    end  
end

gs_replicator_billing() = "1ybqBJIY55FRqf7A-DvxhxLiFsDytJsDKb3GMCSMMbUs"
gs_replicators_id() = "1QtmmBMEhq5BcoJqMy-FeVrbcsseI7rA_NEjXH94UtV0"
gs_arrivals_id() = "1tmOuid7s7fMhj7oAG_YNHAjRd7bmr7YDM5QKLF6LXys"
gs_DAS_id() = "1VE2t7Ia2UCWPpcIOAcqBqGH9Q8X1LHGFk7uUrcCqMbg"
gs_arrivals_url() = "https://docs.google.com/spreadsheets/d/1VE2t7Ia2UCWPpcIOAcqBqGH9Q8X1LHGFk7uUrcCqMbg/edit"
gs_jpe() = "1Pa-qShyqE57CdUXHlhHD95wIP9MFPJG9xmlzTVPeGzA"
gs_reports_id() = "1R74dGMJ2UAfSSVCmjSQLo-qflGRXvNnDGD9ZCEebtTw"


gs_date(x) = Date(x, dateformat"dd/mm/yyyy")
gs_timestamp(x) = Date(x, dateformat"dd/mm/yyyy H:M:S")
parsebool(x::Union{String,Missing}) = ismissing(x) ? missing : (lowercase(x) == "yes" ? true : false)

get_case_id(journal,slug,round; fpath = true) = fpath ? joinpath(journal, slug, string(round)) : string(journal,"-", slug,"-R", string(round))

function get_dbox_loc(journal,slug,round; full = false)
    cid = get_case_id(journal,slug,round)

    if !full 
        "/" * cid
    else
        joinpath(ENV["JPE_DBOX_APPS"],cid)
    end
end

"""
    setup_dropbox_structure!(r::DataFrameRow, dbox_token; sendauthor=true)

Creates the necessary folder structure in Dropbox for a paper and optionally
creates file requests for the replication package and paper appendices.

# Arguments
- `r::DataFrameRow`: A row from the papers dataframe containing paper information
- `dbox_token`: Dropbox authentication token
- `sendauthor::Bool=true`: Whether to create file requests for authors

# Returns
- The updated DataFrameRow with file request information
"""
function setup_dropbox_structure!(r::DataFrameRow, dbox_token)
    # Get case ID for file request naming
    cid = get_case_id(r.journal, r.paper_slug, r.round)

    @debug "creating for $cid"
    
    # Set up paths
    r.file_request_path = get_dbox_loc(r.journal, r.paper_slug, r.round)
    r.file_request_path_full = get_dbox_loc(r.journal, r.paper_slug, r.round, full = true)
    r.repl_package_path = joinpath(r.file_request_path,"replication-package")
    r.paper_path = joinpath(r.file_request_path,"paper-appendices")
    r.paper_source_path = joinpath(r.file_request_path,"paper-author")

    # Create directories
    mr = string(ENV["JPE_DBOX_APPS"], r.repl_package_path)
    mp = string(ENV["JPE_DBOX_APPS"], r.paper_path)
    ms = string(ENV["JPE_DBOX_APPS"], r.paper_source_path)
    mkpath(mr)
    mkpath(mp)
    mkpath(ms)

    # Create file requests if needed
    @debug "fr exists?" dbox_fr_exists(dbox_token,r.repl_package_path)
    @debug "old frs" r.file_request_id_pkg r.file_request_url_pkg r.file_request_id_paper r.file_request_url_paper r.file_request_id_paper_source r.file_request_url_paper_source
    # if !dbox_fr_exists(dbox_token,r.repl_package_path)
        fr_pkg          = dbox_create_file_request(r.repl_package_path, "$(cid) package upload", dbox_token)
        fr_paper        = dbox_create_file_request(r.paper_path, "$(cid) paper upload", dbox_token)
        fr_paper_source = dbox_create_file_request(r.paper_source_path, "$(cid) paper source (tex/pdf) upload", dbox_token)
        r.file_request_id_pkg = fr_pkg["id"]
        r.file_request_id_paper = fr_paper["id"]
        r.file_request_id_paper_source = fr_paper_source["id"]
        r.file_request_url_pkg = fr_pkg["url"]
        r.file_request_url_paper = fr_paper["url"]
        r.file_request_url_paper_source = fr_paper_source["url"]
    # else
    #     @warn "file request exists at $(r.repl_package_path)"
    # end

    @debug "new frs" r.file_request_id_pkg r.file_request_url_pkg r.file_request_id_paper r.file_request_url_paper r.file_request_id_paper_source r.file_request_url_paper_source
end

"""
    google_arrivals()

Ingest new papers into the database from Google Sheets, send file requests to authors and JO,
and store in the papers table. This function is designed to be robust against database corruption
by using transactions and proper error handling for database operations.

# Returns
- The new rows that were added to the database
"""
function google_arrivals()
    # Step 1: Read data from Google Sheets - this already uses db_append_new_df internally
    # which now has improved transaction handling
    x = read_google_arrivals( )

    # If no new data, use existing data from database
    if isnothing(x)
        # no new papers to process. still look for non-processed ones
        x1 = @chain db_df("form_arrivals") begin
            @subset(.! :processed)
        end
        @info "still $(nrow(x1)) arrivals to process"
    else
        x1 = x
    end
    
    # Prepare data for database
    y = prepare_arrivals_for_db(x1)
    
    # Create a backup before processing
    # This is a critical step for data integrity
    db_write_backup("papers_backup", y)
    
    # Ensure required tables exist before processing rows
    db_ensure_table_exists("papers")
    db_ensure_table_exists("iterations")
    
    # Process each row
    for r in eachrow(y)
        ghid = string(r.journal, "-", sanitize_repo_name(r.surname_of_author), "-", r.paper_id)
        @info "processing $ghid"
        cid = get_case_id(r.journal, r.paper_slug, r.round)

        # create folder structure and file requests
        setup_dropbox_structure!(r, dbox_token)

        # create gh repo for this package from template
        r.gh_org_repo = "JPE-Reproducibility/" * ghid
        
        @debug "repo exists?" gh_repo_exists(r.gh_org_repo)

        if !gh_repo_exists(r.gh_org_repo)
            gh_silent_run(`gh repo create $(r.gh_org_repo) --private --template JPE-Reproducibility/JPEtemplate`)
            
            wait_for_branch(r.gh_org_repo,"main")

            gh_create_branch_on_github_from(r.gh_org_repo,"main","round$(r.round)")
            # set new default branch
            gh_silent_run(`gh api -X PATCH repos/$(r.gh_org_repo) -f default_branch=round$(r.round)`)
        else
            @info "repo $(r.gh_org_repo) already exists"
        end

        r.github_url = "https://github.com/" * r.gh_org_repo

        # send email to authors
        println("notify author and JO for $(r.paper_slug)?")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option 
        if request(yes_no_menu) == 1
            gmail_file_request(r.firstname_of_author, r.paper_id, r.title, r.file_request_url_pkg, author_email(r.email_of_author), email2 = ismissing(r.email_of_second_author) ? nothing : author_email(r.email_of_second_author), paper_url = r.file_request_url_paper_source)

            r.date_with_authors = Dates.today()

            # send email to JO
            gmail_file_request(r.surname_of_author, r.paper_id, r.title, r.file_request_url_paper, JO_email(), JO = true)
            
            # Update status to "with_author" (was "new_arrival")
            r.status = "with_author"
        end
        
        println("add to database and set to processed in arrivals?")
        yes_no_menu = RadioMenu(["Yes","No"])  # Default is first option 
        if request(yes_no_menu) == 1

            # Add row to papers table using db_append_new_row with the original DataFrame for type information
            db_append_new_row("papers", "paper_id", r)
            
            # Add row to iterations table (using composite key)
            # We need to exclude timestamp from iterations table
            iter_row = select(DataFrame([r]), Not([:timestamp,:status]))[1, :]
            db_append_new_row("iterations", ["paper_id", "round"], iter_row)
            
            db_update_cell("form_arrivals", "paper_id = $(r.paper_id)", "processed", true)
        else
            println("paper not added to datatbase.")
        end
    end

    # Final security backup after all processing
    db_write_backup("papers", y)
    
    # Add missing columns to iterations if needed
    mi = db_add_missing_columns("iterations")

    db_bk_create()
    
    return y
end

function db_read_all_arrivals()
    with_db() do con
        DBInterface.execute(con, "SELECT * FROM form_arrivals") 
    end
end

"""
    db_append_new_df(table::String, row_hash_var::Union{String, Vector{String}}, df::DataFrame)

Append new rows from a dataframe to a database table.
This function handles both creating a new table and appending to an existing one.
It uses transactions and error handling to ensure database integrity.

# Arguments
- `table::String`: The name of the table to append to
- `row_hash_var::Union{String, Vector{String}}`: The column name(s) to use for identifying unique rows.
  Can be a single column name as a String or multiple column names as a Vector{String}.
  For tables with composite primary keys (like "reports" with paper_id and round), use a vector.
- `df::DataFrame`: The dataframe containing the rows to append

# Returns
- The new rows that were appended, or the entire dataframe if a new table was created
- `nothing` if no new rows were added
"""
function db_append_new_df(table::String, row_hash_var::Union{String, Vector{String}}, df::DataFrame)
    # Validate table name to prevent SQL injection
    if !occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", table)
        error("Invalid table name: $table")
    end
    
    # Make a copy of the dataframe to avoid modifying the original
    df_copy = copy(df)
    
    exists = db_table_exists_and_not_empty(table)

    if exists 
        # Use robust_db_operation for better transaction management
        return robust_db_operation() do con
            if row_hash_var isa String
                # Single column case - original behavior
                # Get existing rows
                existing = DataFrame(DBInterface.execute(con, "SELECT $row_hash_var FROM $table"))
                
                # Find new rows using a more robust method
                new_rows = antijoin(df_copy, existing; on=row_hash_var, matchmissing=:notequal)
            else
                # Multiple columns case
                # Construct the SQL query to select all key columns
                columns_str = join(row_hash_var, ", ")
                existing = DataFrame(DBInterface.execute(con, "SELECT $columns_str FROM $table"))
                
                # Find new rows using antijoin with multiple columns
                new_rows = antijoin(df_copy, existing; on=row_hash_var, matchmissing=:notequal)
            end
            
            if nrow(new_rows) > 0
                # Register the dataframe and insert new rows
                DuckDB.register_data_frame(con, new_rows, "new_rows")
                query = string("INSERT INTO ", table, " SELECT * FROM new_rows")
                DBInterface.execute(con, query)
                
                @info "Appended $(nrow(new_rows)) new rows to $table"
                return new_rows
            else
                @info "No new rows to import into existing table."
                return nothing
            end
        end
    else
        # Table doesn't exist, create it
        return robust_db_operation() do con
            DuckDB.register_data_frame(con, df_copy, "df_new")
            query = string("CREATE OR REPLACE TABLE ", table, " AS SELECT * FROM df_new")
            DBInterface.execute(con, query)
            
            @info "Created table $table and imported all data from df."
            return df_copy
        end
    end
end

"""
reads the entire google form about arrivals from the JO
does some quick cleaning of names
by default appends new rows to the local database
"""
function read_google_arrivals( )

    gs4_auth()
    gs_arrivals = gs4_DAS()

    # create a clean df from gs_arrivals
    df = gs_arrivals |> polish_names |> DataFrame

    # rename
    DataFrames.rename!(df, 
        "first_name_of_author" => "firstname_of_author",
        "please_indicate_the_journal" => "journal",
        "email_of_second_author_(if_applicable)" => "email_of_second_author",
        "manuscript_title" => "title",
        "manuscript_id_in_editorial_manager" => "paper_id",
        "does_this_submission_contain_numerical_work_of_any_kind" => "pure_theory",
        "is_any_of_the_data_used_in_this_manuscript_subject_to_access_restrictions" => "is_confidential",
        "can_the_confidential_data_temporarily_be_shared_with_the_data_editor_for_replication_checks" => "share_confidential",
        "does_the_package_contain_a_main_driver_script_to_create_all_tables_figures_and_in_text_numbers" => "has_driver_script",
        "i_agree_that_after_successful_completion_of_reproducility_checks_my_package_will_be_deposited_on_the_jpe_dataverse" => "agree_dataverse"
    )
    if nrow(df) > 0
        df.paper_id .= google_paperid(df,"paper_id")
        df.journal .= clean_journalname.(df.journal)
        df.paper_slug = get_paper_slug.(passmissing(sanitize_repo_name).(df.surname_of_author),df.paper_id)
        df.processed .= false
    end

    subset!(df, :pure_theory => ByRow(!=("No - Pure theory paper")))
    
    # needs to look like this
    n = [
        "timestamp",
        "journal",
        "paper_id",
        "title",
        "firstname_of_author",
        "surname_of_author",
        "email_of_author",
        "email_of_second_author",
        "handling_editor",
        "is_confidential",
        "share_confidential",
        "comments",
        "paper_slug",
        "processed"
    ]

    select!(df,n)

    # return df
    # save in db
    # Read existing table, or create it
    db_write_backup("arrivals",df)

    new_rows = db_append_new_df("form_arrivals","paper_id",df)
    return new_rows
end

function read_replicators()
    gs4_auth()
    gs_reports = gs4_get_replicators()
    # create a clean df from gs_arrivals
    df = gs_reports |> polish_names |> DataFrame
    return df

end

function gs4_get_former_replicators()
    rcopy(R"""
    googlesheets4::read_sheet($(gs_replicators_id()), sheet = 'former_replicators')
    """)
end

function gs4_append_former_replicators(d::DataFrame)
    R"""
    googlesheets4::sheet_append($(gs_replicators_id()), data = $(d), sheet = 'former_replicators')
    """
end

"""
    gs4_delete_confirmed_rows(sheet_rows::Vector{Int})

Deletes the given 1-indexed sheet row numbers (as they appear in the Google
Sheets UI, header included) from the `confirmed` tab, shifting remaining
rows up. Unlike rewriting the whole sheet, this preserves formatting, data
validation (e.g. dropdowns), and conditional formatting on untouched rows
and columns.
"""
function gs4_delete_confirmed_rows(sheet_rows::Vector{Int})
    for row in sort(sheet_rows, rev = true)
        rng = "confirmed!$(row):$(row)"
        R"""
        googlesheets4::range_delete($(gs_replicators_id()), range = $(rng), shift = "up")
        """
    end
end

"""
    replicator_start_date(email::AbstractString)

Infers the date a replicator first became active from the local database,
as the earliest `date_assigned_repl` (iterations, columns `replicator1`/
`replicator2`) or `timestamp` (reports, columns `email_of_replicator_1`/
`email_of_replicator_2`) recorded against `email`. Returns `missing` if no
record is found.
"""
function replicator_start_date(email::AbstractString)
    with_db() do con
        q = """
        SELECT MIN(d) AS start_date FROM (
            SELECT date_assigned_repl AS d FROM iterations WHERE replicator1 = ? OR replicator2 = ?
            UNION ALL
            SELECT CAST(timestamp AS DATE) AS d FROM reports WHERE email_of_replicator_1 = ? OR email_of_replicator_2 = ?
        ) sub
        WHERE d IS NOT NULL
        """
        stmt = DBInterface.prepare(con, q)
        df = DataFrame(DBInterface.execute(stmt, (email, email, email, email)))
        nrow(df) == 0 ? missing : df.start_date[1]
    end
end

"""
    retire_replicators!(emails::Vector{<:AbstractString}; left::Date = Dates.today())

Moves replicators identified by `emails` from the active `confirmed` tab of
the replicators Google Sheet to the `former_replicators` history tab,
recording their GitHub username, an inferred start date
([`replicator_start_date`](@ref)), and the given `left` date. Removes the
corresponding rows from `confirmed`, and removes each replicator's GitHub
username (where on file) from the `JPE-Reproducibility` GitHub organization
via [`gh_remove_org_member`](@ref).

Emails already present in `former_replicators`, or not found in `confirmed`,
are skipped (and reported) rather than erroring out the whole batch.
Replicators with no GitHub username on file are retired from the sheet but
skipped for org removal (reported in `no_gh_username`).

Under `JPE_TEST=1`, no sheet writes and no GitHub org removal happen; the
function only logs what would have been done.

Removing rows from `confirmed` is done via targeted row deletion
([`gs4_delete_confirmed_rows`](@ref)), not a full-sheet rewrite, so
formatting, data validation (e.g. dropdowns), and conditional formatting on
the rest of the sheet are left untouched.

Returns a `NamedTuple` with `retired`, `not_found`, `already_former`
(email vectors), `gh_removed`, `gh_failed`, and `no_gh_username` (username/
email vectors).
"""
function retire_replicators!(emails::Vector{<:AbstractString}; left::Date = Dates.today(),
                              auth::Function = gs4_auth,
                              get_confirmed::Function = gs4_get_replicators,
                              get_former::Function = gs4_get_former_replicators,
                              remove_org_member::Function = gh_remove_org_member,
                              append_former::Function = gs4_append_former_replicators,
                              delete_confirmed_rows::Function = gs4_delete_confirmed_rows)
    auth()
    confirmed = get_confirmed()
    former = get_former()

    already_former = intersect(emails, former.email)
    candidates = setdiff(emails, already_former)

    mask = coalesce.(in.(confirmed.email, Ref(candidates)), false)
    # +1 to account for the header row, so these are 1-indexed Sheets row numbers
    sheet_rows = findall(mask) .+ 1
    to_retire = confirmed[mask, :]
    not_found = setdiff(candidates, to_retire.email)

    gh_removed = String[]
    gh_failed = String[]
    no_gh_username = String[]

    if nrow(to_retire) > 0
        to_retire = copy(to_retire)
        to_retire.started = replicator_start_date.(to_retire.email)
        to_retire.left = fill(left, nrow(to_retire))
        DataFrames.rename!(to_retire, "Name" => "name", "OS" => "os", "github username" => "github_username")

        test_mode = get(ENV, "JPE_TEST", "0") == "1"

        for r in eachrow(to_retire)
            username = r.github_username
            if ismissing(username) || isempty(strip(username))
                push!(no_gh_username, r.email)
            elseif test_mode
                @info "JPE_TEST: would remove $username from the GitHub org"
            elseif remove_org_member(username)
                push!(gh_removed, username)
            else
                push!(gh_failed, username)
            end
        end

        if test_mode
            @info "JPE_TEST: would retire $(to_retire.email) as of $left"
        else
            append_former(select(to_retire, :name, :email, :os, :github_username, :started, :left))
            delete_confirmed_rows(sheet_rows)
        end
    end

    return (retired = to_retire.email, not_found = not_found, already_former = already_former,
            gh_removed = gh_removed, gh_failed = gh_failed, no_gh_username = no_gh_username)
end

retire_replicator!(email::AbstractString; left::Date = Dates.today()) =
    retire_replicators!([email]; left = left)

"""
reads the entire google form with reports from replicators
"""
function read_google_reports( ; append = true)

    gs4_auth()
    gs_reports = gs4_reports()

    # create a clean df from gs_arrivals
    df = gs_reports |> polish_names |> DataFrame

    df.round = convert.(Int,df.round)

    # rename
    nm = names(df)
    nm = replace.(nm, "_(if_applicable)" => "", 
        "replication_successul" => "is_success",
        "does_the_package_rely_on_confidential_data_i_e_not_all_required_data_can_be_included_in_the_package" => "is_confidential",
        "was_the_confidential_data_shared_with_us" => "shared_confidential",
        "did_you_perform_a_remote_replication" => "is_remote",
        "did_the_package_contain_high_performance_computing_(hpc)_requirements_(whether_or_not_we_ran_those_parts)" => "is_HPC",
        "what_was_the_total_runtime_of_this_package_in_hours" => "running_time_of_code",
        "quality_assessment_of_readme" => "readme_quality",
        "package_complexity_assessment" => "package_complexity",
        "did_push_your_report_to_the_github_repo_of_this_paper" => "did_push"
    )

    DataFrames.rename!(df,nm)
    select!(df, Not([:please_enter_the_password_for_this_form,:did_push, :email_address]))

    if nrow(df) > 0
        df.paper_id .= google_paperid(df,"paper_id")
        df.journal .= clean_journalname.(df.journal)
        transform!(df, ["is_$i" => (x -> yesno_bool.(x)) => "is_$i" for i in ["success","confidential","remote","HPC"]])
        df.shared_confidential .= yesno_bool.(df.shared_confidential)
    end

    # save in db
    # Read existing table, or create it
    db_write_backup("reports",df)

    if append
        # paper_id + round + timestamp: several reports per paper/round are allowed (e.g. after reassign_replicator)
        new_rows = db_append_new_df("reports", ["paper_id", "round", "timestamp"], df)
        return new_rows
    else
        return df
    end
end

function google_paperid(df,var::String)
    x = df[!,var]
    r = if collect(skipmissing(x))[1] isa Number
        passmissing(floor).(Int,x) 
    else
        passmissing(floor).(Int,passmissing(parse).(Float64,x))
    end
    string.(r)
end

clean_journalname(j::String) = replace(j, ":" => "-")
get_paper_slug(last,id) = last * "-" * id
get_paper_slug(journal,last,id) = journal * "-" * last * "-" * id


# adding to papers table
function prepare_arrivals_for_db(df0::DataFrame)

    df = copy(df0)

    df.first_arrival_date .= Date.(df.timestamp)
    df.is_confidential     = parsebool.(df.is_confidential)
    df.share_confidential   = parsebool.(df.share_confidential)
    df.status           .= "new_arrival"
    df.round            .= 1
    df.file_request_id_pkg = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_path = Array{Union{Missing, String}}(missing, nrow(df))
    df.repl_package_path = Array{Union{Missing, String}}(missing, nrow(df))
    df.paper_path = Array{Union{Missing, String}}(missing, nrow(df))
    df.paper_source_path = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_path_full = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_url_pkg = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_id_paper = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_url_paper = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_id_paper_source = Array{Union{Missing, String}}(missing, nrow(df))
    df.file_request_url_paper_source = Array{Union{Missing, String}}(missing, nrow(df))

    df.date_with_authors = Array{Union{Missing, Date}}(missing, nrow(df))
    df.is_remote         = Array{Union{Missing, Bool}}(missing, nrow(df))
    df.is_HPC            = Array{Union{Missing, Bool}}(missing, nrow(df))
    df.data_statement    = Array{Union{Missing, String}}(missing, nrow(df))
    df.software          = Array{Union{Missing, String}}(missing, nrow(df))
    df.github_url        = Array{Union{Missing, String}}(missing, nrow(df))
    df.gh_org_repo        = Array{Union{Missing, String}}(missing, nrow(df))

    # don't return the processed column
    return select!(df, Not(:processed))
end


function store_arrivals(df::DataFrame)

    news = db_append_new_df("papers", "paper_id", df)

    @info "done importing."
end
