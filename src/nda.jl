#  Non-disclosure agreement (NDA) for anonymous data providers.
#
#  The NDA text lives on the public website, in
#  jpedataeditor.github.io/emails/verify-data-agreement.qmd, where its blanks are
#  `{{< meta nda-* >}}` shortcodes with "______" defaults. `nda(paperID)`
#  renders a copy of that file with the blanks filled in from the database.

const NDA_TEMPLATE = joinpath(homedir(), "git", "jpe", "jpedataeditor.github.io", "emails", "verify-data-agreement.qmd")

"""
    nda_markdown_escape(s) -> String

Backslash-escape the characters that would otherwise turn into Markdown markup
when a database string (e.g. a paper title with `*` or `_`) is placed in a
Quarto metadata value.
"""
nda_markdown_escape(s::AbstractString) = replace(String(s), r"([\\`*_\[\]<>#])" => s"\\\1")

"""
    nda_fill_frontmatter(qmd::AbstractString, values::AbstractDict) -> String

Replace the value of each top-level front-matter key `k => v` in `values`
(lines `k: ...`) with `v`, Markdown-escaped and JSON-quoted (valid YAML).
Errors if a key is missing from the front matter, so a template change can't
silently leave a blank unfilled.
"""
function nda_fill_frontmatter(qmd::AbstractString, values::AbstractDict)
    m = match(r"\A---\n(.*?)\n---\n"s, qmd)
    m === nothing && error("NDA template has no YAML front matter")
    fm = m.captures[1]
    for (k, v) in values
        re = Regex("^" * k * ":.*\$", "m")
        occursin(re, fm) || error("NDA template front matter has no `$k:` line")
        fm = replace(fm, re => k * ": " * JSON.json(nda_markdown_escape(v)))
    end
    "---\n" * fm * "\n---\n" * qmd[length(m.match)+1:end]
end

"""
    nda_values(paper; date = today()) -> Dict{String,String}

Values for the NDA blanks from a `papers` row: date of the agreement and the
Recipient's (Data Editor's) signature date are `date`; disclosing party is the
corresponding author; the paper line is "<title> (JPE manuscript <paper_id>)".
"""
function nda_values(paper; date::Date = today())
    datestr = Dates.format(date, "d U yyyy")
    author = strip(string(coalesce(paper.firstname_of_author, ""), " ", coalesce(paper.surname_of_author, "")))
    title = strip(coalesce(paper.title, ""))
    isempty(author) && error("paper $(paper.paper_id): no author name in the database")
    isempty(title) && error("paper $(paper.paper_id): no title in the database")
    Dict(
        "nda-date" => datestr,
        "nda-party" => author,
        "nda-paper" => "$title (JPE manuscript $(paper.paper_id))",
        "nda-recipient-date" => datestr,
        "nda-party-name" => author,
    )
end

"""
    nda(paperID; outdir = joinpath(homedir(), "Downloads"), date = today(), template = NDA_TEMPLATE) -> String

Render the data-provider NDA for `paperID` as a PDF with paper title,
corresponding author's name (disclosing party) and `date` (agreement date
and the Data Editor's signature date) filled in. The author's own signature
date stays blank. Returns the path of the PDF, `<outdir>/NDA-<paper_slug>.pdf`.

Needs `quarto` on the PATH. The template is the public website's
`emails/verify-data-agreement.qmd`; it is copied to a temp dir and never
modified.
"""
function nda(paperID; outdir::AbstractString = joinpath(homedir(), "Downloads"),
             date::Date = today(), template::AbstractString = NDA_TEMPLATE)
    df = db_filter_paper(string(paperID))
    nrow(df) == 0 && error("paper $paperID not found in the database")
    nda_render(df[1, :]; outdir, date, template)
end

"""
    nda_render(paper; outdir, date = today(), template = NDA_TEMPLATE) -> String

Render the NDA PDF for a `papers` row (anything with `paper_id`, `paper_slug`,
`title`, `firstname_of_author`, `surname_of_author`). See [`nda`](@ref).
"""
function nda_render(paper; outdir::AbstractString, date::Date = today(),
                    template::AbstractString = NDA_TEMPLATE)
    isfile(template) || error("NDA template not found at $template")
    filled = nda_fill_frontmatter(read(template, String), nda_values(paper; date))
    slug = coalesce(paper.paper_slug, string(paper.paper_id))
    mkpath(outdir)
    out = joinpath(outdir, "NDA-$(slug).pdf")
    mktempdir() do d
        write(joinpath(d, "nda.qmd"), filled)
        run(Cmd(`quarto render nda.qmd --to typst --output nda.pdf --quiet`; dir = d))
        cp(joinpath(d, "nda.pdf"), out; force = true)
    end
    @info "✓ NDA for $(paper.paper_id) written to $out"
    out
end
