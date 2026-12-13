
# Replicator checklist: a deterministic (no LLM call) aggregator over
# material the automated pipeline already produced for this paper --
# Stage D's crosscheck verdicts, the raw-data provenance stage, Stage R's LLM README review, and the refine.ink referee review -- into
# one short `report-replicator-checklist.md` the replicator can read first,
# instead of a bare link to `large-reports/` and "go read everything".
#
# Several of those reports already contain their own prioritized signal for
# free: Stage D's "Missing"/"Plausible" verdicts and `orphan_code_files` ARE
# an attention list; Stage R's review carries a verdict, finding counts
# and severity-tagged findings. This just extracts and restates those pieces --
# no new reasoning, no new cost. A synthesizing LLM pass across all of them
# (to connect e.g. a Stage D "Missing" data-source claim to a Stage R
# citation-vagueness flag about that same source) is a possible later
# upgrade, not this.

"""
    crosscheck_checklist_section(gen_dir::String) -> String

Extract the attention-worthy bits of Stage D's `crosscheck.json` (if it
exists under `gen_dir`): overall coverage, every claim verdicted "Missing"
or "Plausible" (sorted Missing-first), and `orphan_code_files`. Returns a
placeholder note if `crosscheck.json` doesn't exist (Stage D hasn't run).
"""
function crosscheck_checklist_section(gen_dir::String)
    crosscheck_path = joinpath(gen_dir, "crosscheck.json")
    isfile(crosscheck_path) || return "_(not available -- Stage D crosscheck hasn't run yet)_"

    data = JSON.parsefile(crosscheck_path)
    verdicts = get(data, "verdicts", [])
    orphan_code_files = get(data, "orphan_code_files", [])
    coverage = get(data, "coverage", Dict())

    rank = Dict("Missing" => 1, "Plausible" => 2)
    needs_attention = filter(v -> haskey(rank, v["verdict"]), verdicts)
    sort!(needs_attention, by = v -> rank[v["verdict"]])

    io = IOBuffer()
    overall = get(coverage, "overall", missing)
    println(io, "Coverage: $(ismissing(overall) ? "n/a" : "$(overall)%") ($(length(verdicts)) claims checked).")
    println(io)
    if isempty(needs_attention)
        println(io, "No claims came back \"Missing\" or \"Plausible\" -- every claim had direct supporting evidence.")
    else
        println(io, "Claims worth a closer look:")
        println(io)
        for v in needs_attention
            println(io, "- **[$(v["verdict"])]** $(v["claim_type"]) `$(v["claim_label"])`: $(v["rationale"])")
        end
    end
    if !isempty(orphan_code_files)
        println(io)
        println(io, "Code files with no claim connected to them (worth a \"what does this actually do\" check):")
        println(io)
        for f in orphan_code_files
            println(io, "- `$f`")
        end
    end
    return String(take!(io))
end

"""
    readme_review_checklist_section(gen_dir::String) -> String

Extract the `## Final Assessment` section verbatim from Stage R's
`report-readme-review.md` under `gen_dir` (the rubric's own prompt ends
every review there, with a verdict and prioritized fix list already
written by the model). Newer readme-review skill output (v0.1.0+) has no
such section; for those, returns the header's `Verdict:` and `Findings:`
lines plus every `**High**` finding bullet instead. Returns a placeholder
note if the report doesn't exist, or if it has neither format.
"""
function readme_review_checklist_section(gen_dir::String)
    path = joinpath(gen_dir, "report-readme-review.md")
    isfile(path) || return "_(not available -- Stage R LLM README review hasn't run)_"

    content = read(path, String)
    m = match(r"(?s)## Final Assessment.*"i, content)
    isnothing(m) || return strip(m.match)

    # Newer readme-review skill output (v0.1.0+, Template v1.2) has no
    # "## Final Assessment": the verdict and finding counts sit in a header
    # bullet block ("- Verdict: ...", "- Findings: ..."), and findings are
    # severity-tagged bullets ("- **High** — ...") under A/B/C sections.
    verdict = match(r"(?m)^\s*-\s*Verdict:\s*(.+)$", content)
    counts = match(r"(?m)^\s*-\s*Findings:\s*(.+)$", content)
    high = [strip(l) for l in split(content, '\n') if occursin(r"^\s*-\s*\*\*High\*\*", l)]

    (isnothing(verdict) && isnothing(counts) && isempty(high)) &&
        return "_(Stage R review found, but it has neither a \"## Final Assessment\" section nor a Verdict/Findings summary)_"

    io = IOBuffer()
    isnothing(verdict) || println(io, "**Verdict:** ", strip(verdict.captures[1]))
    isnothing(counts) || println(io, "\n**Findings:** ", strip(counts.captures[1]))
    if !isempty(high)
        println(io, "\nHigh-severity findings:\n")
        foreach(l -> println(io, l), high)
    end
    println(io, "\nSee `generated/report-readme-review.md` for all findings.")
    return strip(String(take!(io)))
end

"""
    refine_checklist_section(refine_status, refine_digest, refine_report_link) -> String

Build the referee-review section from already-fetched values (no DB/network
access here, for testability -- the caller, `build_replicator_checklist`,
is responsible for reading `refine_status`/`refine_digest` off the
`iterations` row and minting `refine_report_link` via
`dbox_folder_file_link`). Returns a placeholder note unless
`refine_status == "done"`.
"""
function refine_checklist_section(refine_status, refine_digest, refine_report_link)
    status_str = ismissing(refine_status) ? "not started" : string(refine_status)
    (!ismissing(refine_status) && refine_status == "done") ||
        return "_(not available -- referee review via refine.ink: $status_str)_"

    io = IOBuffer()
    println(io, ismissing(refine_digest) ? "(done, but no digest recorded)" : refine_digest)
    if !isnothing(refine_report_link)
        println(io)
        println(io, "Full referee review: <$refine_report_link>")
    end
    return String(take!(io))
end

"""
    provenance_checklist_section(gen_dir::String) -> String

Attention list from the raw-data provenance stage's `provenance.json` (if it
exists under `gen_dir`): high-severity inputs (derived data with no upstream
code, undocumented raw data, restricted data with no access route), cited
sources no code reads, then medium items (incomplete access documentation,
unclear) as one line each. Severity comes from
`PackageScanner.provenance_severity`, same as the full report. Returns a
placeholder note if the stage hasn't run.
"""
function provenance_checklist_section(gen_dir::String)
    path = joinpath(gen_dir, "provenance.json")
    isfile(path) || return "_(not available -- raw-data provenance stage hasn't run; see `run_paper_provenance`)_"

    data = JSON.parsefile(path)
    inputs = get(data, "inputs", [])
    unbacked = get(data, "sources_without_raw_input", [])
    sev = PackageScanner.provenance_severity
    high = filter(i -> sev(i) == "High", inputs)
    med = filter(i -> sev(i) == "Medium", inputs)

    io = IOBuffer()
    println(io, "$(length(inputs)) pipeline input(s) classified: $(length(high)) high, $(length(med)) medium; ",
                "$(length(unbacked)) cited source(s) with no input in the code.")
    println(io)
    if isempty(high) && isempty(unbacked) && isempty(med)
        println(io, "Every pipeline input traces to documented raw data.")
    end
    if !isempty(high) || !isempty(unbacked)
        println(io, "Check first:")
        println(io)
        for i in high
            gaps = something(get(i, "access_gaps", nothing), "")
            println(io, "- **[$(i["classification"])]** `$(i["file"])`: ", isempty(gaps) ? i["evidence"] : gaps)
        end
        for u in unbacked
            println(io, "- **[no input in code]** $(u["source"]): $(u["issue"])")
        end
        println(io)
    end
    if !isempty(med)
        println(io, "Incomplete access documentation or unclear:")
        println(io)
        for i in med
            gaps = something(get(i, "access_gaps", nothing), i["evidence"])
            println(io, "- `$(i["file"])` ($(i["classification"])): $gaps")
        end
    end
    return String(take!(io))
end

"""
    build_replicator_checklist(paperID; round = nothing, force = false)

Deterministic replicator-facing triage note: aggregates Stage D's crosscheck
verdicts, Stage R's LLM README
review, and the refine.ink referee digest into one short
`report-replicator-checklist.md`, written into the paper's `generated/`
folder -- no new `claude` call, just extraction of signal those steps
already produced (see module header for why).

Pulls the paper's repo fresh via `gh_pull` (same convention as
`run_paper_crosscheck`/`review_paper_readme`). If `report-replicator-
checklist.md` already exists and `force = false`, returns its cached
content without rebuilding.

Does NOT auto-commit/push: review it before it goes anywhere.
"""
function build_replicator_checklist(paperID; round = nothing, force::Bool = false)
    r, repo_path = gh_pull(paperID; round = round)
    use_round = isnothing(round) ? r.round : round
    gen_dir = joinpath(repo_path, "generated")
    checklist_path = joinpath(gen_dir, "report-replicator-checklist.md")

    if isfile(checklist_path) && !force
        @info "report-replicator-checklist.md already exists at $checklist_path, skipping (force=true to redo)"
        return read(checklist_path, String)
    end

    it = db_filter_iteration(paperID, use_round)
    nrow(it) == 1 || error("no iteration found for $paperID round $use_round")
    row = it[1, :]
    refine_status = hasproperty(row, :refine_status) ? row.refine_status : missing
    refine_digest = hasproperty(row, :refine_digest) ? row.refine_digest : missing

    refine_link = nothing
    if !ismissing(refine_status) && refine_status == "done"
        large_reports_dbox_path = "/" * joinpath(r.journal, r.paper_slug, string(use_round), "large-reports")
        folder_url = dbox_link_at_path(large_reports_dbox_path, dbox_token)
        isnothing(folder_url) || (refine_link = dbox_folder_file_link(folder_url, "refine-referee-report.md"))
    end

    mkpath(gen_dir)
    open(checklist_path, "w") do io
        println(io, "# Replicator Checklist")
        println(io)
        println(io, "_Generated $(Dates.now()) -- a deterministic summary of what the automated checks ",
                     "flagged. This doesn't replace reading the full reports in `generated/`; it's a ",
                     "starting point for where to look first._")
        println(io)
        println(io, "## Crosscheck: claims vs. package (Stage D)")
        println(io)
        println(io, crosscheck_checklist_section(gen_dir))
        println(io)
        println(io, "## Raw-data provenance")
        println(io)
        println(io, provenance_checklist_section(gen_dir))
        println(io)
        println(io, "## README review (Stage R)")
        println(io)
        println(io, readme_review_checklist_section(gen_dir))
        println(io)
        println(io, "## Referee review (refine.ink)")
        println(io)
        println(io, refine_checklist_section(refine_status, refine_digest, refine_link))
    end

    @info "Replicator checklist written to $checklist_path"
    return read(checklist_path, String)
end
