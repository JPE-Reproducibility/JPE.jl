@testset "crosscheck_checklist_section - not available when crosscheck.json missing" begin
    mktempdir() do gen_dir
        @test occursin("not available", JPE.crosscheck_checklist_section(gen_dir))
    end
end

@testset "crosscheck_checklist_section - lists Missing before Plausible, includes orphans" begin
    mktempdir() do gen_dir
        data = Dict(
            "verdicts" => [
                Dict("claim_type" => "table", "claim_label" => "tab:a", "verdict" => "Matched", "rationale" => "fine", "supporting_files" => []),
                Dict("claim_type" => "data_source", "claim_label" => "Census", "verdict" => "Plausible", "rationale" => "weak link", "supporting_files" => []),
                Dict("claim_type" => "figure", "claim_label" => "fig:b", "verdict" => "Missing", "rationale" => "no file", "supporting_files" => []),
            ],
            "coverage" => Dict("overall" => 66.7),
            "orphan_code_files" => ["scripts/unused.R"],
        )
        write(joinpath(gen_dir, "crosscheck.json"), JSON.json(data))

        section = JPE.crosscheck_checklist_section(gen_dir)
        @test occursin("66.7%", section)
        @test occursin("fig:b", section)
        @test occursin("Census", section)
        @test !occursin("tab:a", section)
        @test occursin("scripts/unused.R", section)

        missing_pos = findfirst("fig:b", section)
        plausible_pos = findfirst("Census", section)
        @test first(missing_pos) < first(plausible_pos)
    end
end

@testset "crosscheck_checklist_section - all matched, no orphans" begin
    mktempdir() do gen_dir
        data = Dict(
            "verdicts" => [Dict("claim_type" => "table", "claim_label" => "tab:a", "verdict" => "Matched", "rationale" => "fine", "supporting_files" => [])],
            "coverage" => Dict("overall" => 100.0),
            "orphan_code_files" => [],
        )
        write(joinpath(gen_dir, "crosscheck.json"), JSON.json(data))
        section = JPE.crosscheck_checklist_section(gen_dir)
        @test occursin("No claims came back", section)
        @test !occursin("worth a \"what does this actually do\"", section)
    end
end

@testset "readme_review_checklist_section - not available when report missing" begin
    mktempdir() do gen_dir
        @test occursin("not available", JPE.readme_review_checklist_section(gen_dir))
    end
end

@testset "readme_review_checklist_section - extracts Final Assessment section" begin
    mktempdir() do gen_dir
        write(joinpath(gen_dir, "report-readme-review.md"), """
        # README Review (LLM)

        ## 1. Title and Overview

        Yes, addressed fully.

        ## Final Assessment

        - Verdict: Needs minor revision
        - Fix the license section first
        """)
        section = JPE.readme_review_checklist_section(gen_dir)
        @test occursin("Needs minor revision", section)
        @test occursin("Fix the license section first", section)
        @test !occursin("Title and Overview", section)
    end
end

@testset "readme_review_checklist_section - neither format present" begin
    mktempdir() do gen_dir
        write(joinpath(gen_dir, "report-readme-review.md"), "# README Review\n\nsome content, no final section\n")
        @test occursin("neither a \"## Final Assessment\" section", JPE.readme_review_checklist_section(gen_dir))
    end
end

@testset "readme_review_checklist_section - new skill format (Verdict/Findings header, no Final Assessment)" begin
    mktempdir() do gen_dir
        write(joinpath(gen_dir, "report-readme-review.md"), """
        # README Review (LLM)

        # README review: README.md

        - Skill: readme-review v0.1.0 · Template v1.2 · 2026-12-12
        - Mode: edit (package available)
        - Verdict: Close to the Template, but `data/` is missing.
        - Findings: 1 High · 2 Medium · 1 Low

        ## A. Structure

        - **Medium** — no Controlled Randomness section.
        - **Low** — Overview too long.

        ## B. Content

        - **High** — `data/` folder described but absent.
        - **Medium** — `LICENSE.txt` missing.
        """)
        section = JPE.readme_review_checklist_section(gen_dir)
        @test occursin("**Verdict:** Close to the Template", section)
        @test occursin("**Findings:** 1 High · 2 Medium · 1 Low", section)
        @test occursin("- **High** — `data/` folder described but absent.", section)
        @test !occursin("**Medium**", section)
        @test !occursin("Skill: readme-review", section)
        @test occursin("report-readme-review.md", section)
    end
end

@testset "refine_checklist_section - not started / not done" begin
    @test occursin("not available", JPE.refine_checklist_section(missing, missing, nothing))
    @test occursin("not available", JPE.refine_checklist_section("processing", missing, nothing))
end

@testset "refine_checklist_section - done, with digest and link" begin
    section = JPE.refine_checklist_section("done", "72 comment(s) [major:10, minor:35, suggestion:27] — summary here",
                                            "https://dropbox.example/large-reports?preview=refine-referee-report.md")
    @test occursin("72 comment(s)", section)
    @test occursin("https://dropbox.example/large-reports?preview=refine-referee-report.md", section)
end

@testset "refine_checklist_section - done, no digest recorded" begin
    section = JPE.refine_checklist_section("done", missing, nothing)
    @test occursin("no digest recorded", section)
end

@testset "provenance_checklist_section - not available when provenance.json missing" begin
    mktempdir() do gen_dir
        @test occursin("not available", JPE.provenance_checklist_section(gen_dir))
    end
end

@testset "provenance_checklist_section - high first, unbacked sources, medium with gaps, OK omitted" begin
    mktempdir() do gen_dir
        inp(file, c, d, gaps) = Dict("file" => file, "in_package" => true, "classification" => c, "source" => nothing,
                                     "citation" => nothing, "access_detail" => d, "access_gaps" => gaps, "evidence" => "ev-$file")
        data = Dict(
            "inputs" => [
                inp("data/raw.csv", "raw_cited", nothing, nothing),
                inp("data/panel_clean.dta", "derived_no_upstream", nothing, nothing),
                inp("data/bbg.dta", "restricted_simulated", "partial", "no tickers"),
                inp("data/xwalk.csv", "restricted_simulated", "none", "identities confidential"),
            ],
            "sources_without_raw_input" => [Dict("source" => "IMF BoP", "issue" => "no code reads it")],
            "summary" => "x",
        )
        write(joinpath(gen_dir, "provenance.json"), JSON.json(data))
        s = JPE.provenance_checklist_section(gen_dir)
        @test occursin("4 pipeline input(s) classified: 2 high, 1 medium; 1 cited source(s)", s)
        @test occursin("ev-data/panel_clean.dta", s)
        @test occursin("identities confidential", s)
        @test occursin("IMF BoP", s)
        @test occursin("no tickers", s)
        @test !occursin("data/raw.csv", s)
        @test first(findfirst("panel_clean", s)) < first(findfirst("bbg.dta", s))
    end
end
