#  Pre-filled replicator invoices.
#
#  replicator_billing() computes each replicator's billable jobs, hours and
#  amount; replicator_invoice() turns that into a Quarto file (content after
#  Dropbox/JPE/invoices/template-replicators.docx) in which the replicator only
#  edits their address in the front matter, renders it, and sends back the PDF.

const REPLICATOR_INVOICE_DIR = joinpath(homedir(), "Library", "CloudStorage", "Dropbox", "JPE", "invoices", "replicators")

"USD hourly rate as quoted to replicators (rounded to cents)"
invoice_rate_usd(rate, EUR2USD) = round(rate * EUR2USD, digits = 2)

"""
    invoice_amount_usd(hours, rate, EUR2USD) -> Float64

Amount a replicator invoices: `hours` × the quoted USD rate, rounded to 0.1 USD.
Single source for both the invoice email and the attached invoice document.
"""
invoice_amount_usd(hours, rate, EUR2USD) = round(Float64(hours) * invoice_rate_usd(rate, EUR2USD), digits = 1)

"JPE fiscal year (July-June) containing `d`, as \"2026-27\""
function fiscal_year(d::Date)
    y = month(d) >= 7 ? year(d) : year(d) - 1
    string(y, "-", lpad((y + 1) % 100, 2, '0'))
end

"US-style money: 1234.5 -> \"1,234.50\""
function fmt_usd(x::Real)
    s = string(round(Int, x * 100))
    s = lpad(s, 3, '0')
    whole, cents = s[1:end-2], s[end-1:end]
    whole = replace(whole, r"(?<=\d)(?=(\d{3})+$)" => ",")
    "$whole.$cents"
end

_md_escape(s) = replace(string(s), r"([\\`*_\[\]<>#|])" => s"\\\1")

"""
    replicator_invoice_qmd(; fullname, email, invoice_number, date, period_start, period_end,
                           jobs, rate, EUR2USD) -> String

Quarto source (Typst -> PDF) of a replicator's invoice with everything we know
filled in. The replicator's own details live in the front matter
(`replicator-name`, `replicator-address`, `replicator-phone`, read in the body
via `{{< meta >}}`), so they only edit those lines and run
`quarto render <file>.qmd` -- no R/Julia needed. `jobs` needs columns
`case_id`, `date_completed_repl`, `hours` (hours already capped for [TEST]
entries, as in `replicator_billing`).
"""
function replicator_invoice_qmd(; fullname, email, invoice_number, date::Date, period_start::Date,
                                period_end::Date, jobs::AbstractDataFrame, rate, EUR2USD)
    hours = sum(Float64.(jobs.hours))
    rate_usd = invoice_rate_usd(rate, EUR2USD)
    amount = invoice_amount_usd(hours, rate, EUR2USD)
    fy = fiscal_year(period_end)
    span = "$(Dates.format(period_start, "d U yyyy")) – $(Dates.format(period_end, "d U yyyy"))"
    inv = "INV-$invoice_number"

    rows = join(["| $(_md_escape(r.case_id)) | $(r.date_completed_repl) | $(round(Float64(r.hours), digits = 2)) |"
                 for r in eachrow(sort(jobs, :date_completed_repl))], "\n")

    """
    ---
    # ==== PLEASE EDIT: your details =============================================
    replicator-name: $(JSON.json(String(fullname)))
    replicator-address: "PLEASE FILL IN: street, postcode, city, country"
    replicator-phone: ""
    replicator-email: $(JSON.json(String(email)))
    # ==== then run:  quarto render $(inv).qmd   (needs Quarto >= 1.4) ============
    # ==== and email the resulting PDF to the JPE admin contact: $(jpe_admin_email()) ==
    title: "Invoice $inv"
    format:
      typst:
        papersize: a4
        fontsize: 10pt
        margin:
          x: 22mm
          y: 16mm
    ---

    **{{< meta replicator-name >}}**\\
    {{< meta replicator-address >}}\\
    {{< meta replicator-email >}}\\
    {{< meta replicator-phone >}}

    **INVOICE TO:**\\
    JOURNAL OF POLITICAL ECONOMY\\
    The University of Chicago\\
    Kenneth C. Griffin Department of Economics\\
    5757 S. Woodlawn Avenue\\
    Chicago, IL 60637\\
    Mailing Address: 1126 E. 59th Street, Chicago, IL 60637\\
    Phone: (773) 702-3478 · Email: $(jpe_admin_email())

    Esteban Rossi-Hansberg\\
    Head Editor, Journal of Political Economy\\
    1126 E 59th Street\\
    Chicago, IL 60637

    **SERVICES PROVIDED:**
    Replicator for the *Journal of Political Economy* during the $fy fiscal year,
    for replications completed $span.

    **Amount Due: USD $(fmt_usd(amount))**

    | | |
    |:--|:--|
    | Invoice Number | $inv |
    | Date | $(Dates.format(date, "d U yyyy")) |
    | Replicator Name | {{< meta replicator-name >}} |
    | Replicator Address | {{< meta replicator-address >}} |
    | Payment Amount | USD $(fmt_usd(amount)) |
    | Payment Purpose | Replicator Services for JPE |
    | Notes | Replicator of the *Journal of Political Economy* during the $fy fiscal year. Replications completed $span. |

    **Replications**

    | Case | Completed | Hours |
    |:--|:--|--:|
    $rows
    | **Total** | | **$(round(hours, digits = 2))** |

    Rate: $(rate) EUR per hour = $(rate_usd) USD per hour (1 EUR = $(round(EUR2USD, digits = 2)) USD).
    Total: $(round(hours, digits = 2)) hours × $(rate_usd) USD = **USD $(fmt_usd(amount))**.

    &nbsp;

    Signature: ______________________

    {{< meta replicator-name >}}
    """
end

"""
    replicator_invoice(; outdir = REPLICATOR_INVOICE_DIR, render_preview = true, kwargs...) -> String

Write [`replicator_invoice_qmd`](@ref) to `<outdir>/INV-<number>.qmd` and
return its path. With `render_preview`, also render it once to
`INV-<number>-preview.pdf` next to it (to check it compiles and for your
records; the replicator renders their own copy after adding their address).
"""
function replicator_invoice(; outdir::AbstractString = REPLICATOR_INVOICE_DIR,
                            render_preview::Bool = true, kwargs...)
    qmd = replicator_invoice_qmd(; kwargs...)
    mkpath(outdir)
    base = "INV-$(kwargs[:invoice_number])"
    out = joinpath(outdir, base * ".qmd")
    write(out, qmd)
    if render_preview
        mktempdir() do d
            write(joinpath(d, base * ".qmd"), qmd)
            run(Cmd(`quarto render $(base).qmd --to typst --quiet`; dir = d))
            cp(joinpath(d, base * ".pdf"), joinpath(outdir, base * "-preview.pdf"); force = true)
        end
    end
    out
end
