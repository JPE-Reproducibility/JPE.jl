@testset "provenance_inputs! - builds data-lineage.md from the package, copies claims.json" begin
    mktempdir() do root
        pkg = joinpath(root, "pkg")
        mkpath(joinpath(pkg, "data")); mkpath(joinpath(pkg, "code"))
        write(joinpath(pkg, "data", "raw.csv"), "id,x\n1,2\n")
        write(joinpath(pkg, "data", "panel_clean.dta"), "fake")
        write(joinpath(pkg, "code", "clean.do"), "import delimited \"data/raw.csv\"\nsave \"data/panel_clean.dta\", replace\n")
        write(joinpath(pkg, "code", "analysis.do"), "use \"data/panel_clean.dta\"\n")
        gen = mkpath(joinpath(root, "generated"))
        write(joinpath(gen, "claims.json"), JSON.json(Dict("data_sources" => [Dict("name" => "BLS")])))
        work = mkpath(joinpath(root, "work"))

        JPE.provenance_inputs!(work, pkg, gen)
        md = read(joinpath(work, "data-lineage.md"), String)
        @test occursin("| data/raw.csv | ROOT |", md)
        @test JPE.PackageScanner.count_roots(md) == 1
        @test isfile(joinpath(work, "claims.json"))

        # and it is exactly the bundle run_claude_provenance reads
        mktempdir() do b
            JPE.PackageScanner.write_provenance_bundle(b, work)
            @test occursin("ROOT", read(joinpath(b, "data-lineage.md"), String))
            @test occursin("BLS", read(joinpath(b, "data_sources.json"), String))
        end
    end
end

@testset "provenance_inputs! - no claims.json is fine" begin
    mktempdir() do root
        pkg = mkpath(joinpath(root, "pkg"))
        write(joinpath(pkg, "a.csv"), "x\n1\n")
        write(joinpath(pkg, "a.R"), "d <- read.csv('a.csv')\n")
        work = mkpath(joinpath(root, "work"))
        JPE.provenance_inputs!(work, pkg, mkpath(joinpath(root, "generated")))
        @test isfile(joinpath(work, "data-lineage.md"))
        @test !isfile(joinpath(work, "claims.json"))
    end
end

@testset "package_content_root - strips single-folder wrappers, stops at real content" begin
    mktempdir() do root
        inner = mkpath(joinpath(root, "Author - Package_X", "replication_package"))
        mkpath(joinpath(root, "__MACOSX"))
        write(joinpath(root, ".DS_Store"), "")
        mkpath(joinpath(inner, "data")); write(joinpath(inner, "README.md"), "x")
        @test JPE.package_content_root(root) == inner
        # a folder with files and folders is already the root
        @test JPE.package_content_root(inner) == inner
    end
end

@testset "provenance_log_message - counts match the report verdict" begin
    tr = Dict("archival_detail" => "none", "redistribution" => "unstated", "source_images" => "none",
              "image_map" => "absent", "gaps" => nothing)
    i = Dict{String,Any}("file" => "panel.dta", "in_package" => true, "classification" => "raw_generated",
                         "source" => nothing, "citation" => nothing, "evidence" => "e", "transcription" => tr)
    result = Dict{String,Any}("inputs" => [i], "summary" => "s",
        "sources_without_raw_input" => [Dict("source" => "records", "issue" => "no input")],
        "imputation_statement" => Dict("status" => "absent", "variables" => nothing, "evidence" => "silent"),
        "rng_in_construction" => [])
    msg = JPE.provenance_log_message("P1", 1, 0.15, result, "/r/report.md", "/repo")
    # transcription High + unbacked source High; imputation absent with transcribed input = Medium
    @test occursin("2 high, 1 medium", msg)
    @test occursin("1 cited source(s) with no input", msg)
    @test occursin("imputation statement: Medium", msg)
    @test occursin("random draws in data-construction code: OK", msg)
    @test occursin("\$0.15", msg)
    @test occursin("❌ 2 high-severity", JPE.PackageScanner.render_provenance_report(result))
end
