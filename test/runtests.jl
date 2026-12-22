using JPE
using Test
using DataFrames
using DuckDB
using Dates
using HTTP
using JSON

# Test database configuration
const TEST_DB_PATH = "/Users/floswald/JPE/jpe_test.duckdb"  # Separate test database

# Test database connection function
function with_test_db(f::Function)
    con = DBInterface.connect(DuckDB.DB, TEST_DB_PATH)
    try
        return f(con)
    finally
        DBInterface.close(con)
    end
end

function folder_size(path)
    sum(filesize(joinpath(root, f)) 
        for (root, dirs, files) in walkdir(path) 
        for f in files) / 1024^2
end

@testset "JPE.jl" begin
    # Write your tests here.

    # include("test_duck.jl")
    include("test_dropbox.jl")
    include("test_jpe_db.jl")
    include("test_reporting.jl")
    include("test_dataverse.jl")
    include("test_gmailing.jl")
    include("test_google.jl")
    include("test_actions.jl")
    include("test_nda.jl")
    include("test_invoice.jl")
    include("test_zip.jl")
    include("test_claims_extraction.jl")
    include("test_provenance.jl")
    include("test_report_capping.jl")
    include("test_readme_review.jl")
    include("test_replicator_checklist.jl")
    include("test_safe_error.jl")
end
