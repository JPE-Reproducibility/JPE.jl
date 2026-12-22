@testset "NDA" begin
    paper = (paper_id = "99999991", paper_slug = "Oswald-99999991", title = "Banks: *Credit* & Growth_2 [revised]",
             firstname_of_author = "Jane", surname_of_author = "O'Neil-Smith")
    v = JPE.nda_values(paper; date = Date(2026, 12, 22))
    @test v["nda-date"] == "22 December 2026" == v["nda-recipient-date"]
    @test v["nda-party"] == "Jane O'Neil-Smith" == v["nda-party-name"]
    @test v["nda-paper"] == "Banks: *Credit* & Growth_2 [revised] (JPE manuscript 99999991)"
    @test_throws ErrorException JPE.nda_values(merge(paper, (title = missing,)))

    @test JPE.nda_markdown_escape("a*b_c[d]") == "a\\*b\\_c\\[d\\]"

    qmd = "---\ntitle: \"NDA\"\nnda-date: \"____\"\nnda-party: \"____\"\n---\n\n**Date:** {{< meta nda-date >}}\nnda-date: body line untouched\n"
    out = JPE.nda_fill_frontmatter(qmd, Dict("nda-date" => "22 December 2026", "nda-party" => "A \"B\" C"))
    @test occursin("nda-date: \"22 December 2026\"\n", out)
    @test occursin("nda-party: \"A \\\"B\\\" C\"\n", out)
    @test occursin("title: \"NDA\"", out)
    @test endswith(out, "nda-date: body line untouched\n")     # body never rewritten
    @test_throws ErrorException JPE.nda_fill_frontmatter(qmd, Dict("nda-missing" => "x"))

    # end-to-end render against the real website template (skipped if unavailable)
    if isfile(JPE.NDA_TEMPLATE) && Sys.which("quarto") !== nothing && Sys.which("pdftotext") !== nothing
        mktempdir() do d
            pdf = JPE.nda_render(paper; outdir = d, date = Date(2026, 12, 22))
            @test pdf == joinpath(d, "NDA-Oswald-99999991.pdf") && isfile(pdf)
            txt = read(`pdftotext -layout $pdf -`, String)
            @test occursin("Date: 22 December 2026", txt)
            @test occursin("Disclosing party: Jane O’Neil-Smith", txt) || occursin("Disclosing party: Jane O'Neil-Smith", txt)
            @test occursin("Banks: *Credit* & Growth_2 [revised] (JPE manuscript 99999991)", txt)
            @test !occursin("____", txt)
            @test occursin(r"Date: 22 December 2026\s+Date:\s*$"m, txt)   # author's date stays blank
        end
    else
        @info "skipping NDA render test (template, quarto or pdftotext missing)"
    end
end
