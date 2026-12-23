@testset "replicator invoice" begin
    @test JPE.fiscal_year(Date(2026, 12, 22)) == "2026-27"
    @test JPE.fiscal_year(Date(2027, 3, 1)) == "2026-27"
    @test JPE.fiscal_year(Date(2026, 6, 30)) == "2025-26"
    @test JPE.fmt_usd(491.1) == "491.10"
    @test JPE.fmt_usd(1234.5) == "1,234.50"
    @test JPE.fmt_usd(0.5) == "0.50"
    @test JPE.fmt_usd(1_000_000) == "1,000,000.00"
    # same number the invoice email quotes: hours x rounded USD rate, to 0.1
    @test JPE.invoice_amount_usd(16.7, 25.0, 1.1765) == 491.1
    @test JPE.invoice_rate_usd(25.0, 1.1765) == 29.41

    jobs = DataFrame(case_id = ["JPE-Dube-20250296-R2", "JPE-Conlon-20240907-R3"],
                     date_completed_repl = [Date(2026, 10, 17), Date(2026, 12, 15)],
                     hours = [2.0, 1.0])
    kw = (fullname = "Jonathan Garson", email = "j@example.com", invoice_number = 2590006,
          date = Date(2026, 12, 22), period_start = Date(2026, 9, 15), period_end = Date(2026, 12, 22),
          jobs = jobs, rate = 25.0, EUR2USD = 1.1765)
    q = JPE.replicator_invoice_qmd(; kw...)
    @test occursin("Invoice Number | INV-2590006", q)
    @test occursin("replicator-name: \"Jonathan Garson\"", q)
    @test occursin("replicator-address: \"PLEASE FILL IN", q)
    @test occursin("Amount Due: USD 88.20", q)          # 3h x 29.41 = 88.23 -> 88.2
    @test occursin("2026-27 fiscal year", q)
    @test occursin("15 September 2026 – 22 December 2026", q)
    @test occursin("JPE-Dube-20250296-R2", q) && occursin("**3.0**", q)

    if Sys.which("quarto") !== nothing && Sys.which("pdftotext") !== nothing
        mktempdir() do d
            out = JPE.replicator_invoice(; outdir = d, kw...)
            @test out == joinpath(d, "INV-2590006.qmd") && isfile(out)
            pdf = joinpath(d, "INV-2590006-preview.pdf")
            @test isfile(pdf)
            txt = read(`pdftotext -layout $pdf -`, String)
            @test occursin("INV-2590006", txt) && occursin("USD 88.20", txt)
            @test occursin("Jonathan Garson", txt)               # meta shortcode resolved
            @test occursin("PLEASE FILL IN", txt)
            @test occursin("JPE-Conlon-20240907-R3", txt)
            @test !occursin("{{<", txt)

            # what the replicator does: edit the address, render
            edited = replace(read(out, String), "PLEASE FILL IN: street, postcode, city, country" => "Via Roma 1, 10100 Torino, Italy")
            write(out, edited)
            run(Cmd(`quarto render INV-2590006.qmd --quiet`; dir = d))
            txt2 = read(`pdftotext -layout $(joinpath(d, "INV-2590006.pdf")) -`, String)
            @test occursin("Via Roma 1, 10100 Torino, Italy", txt2) && !occursin("PLEASE FILL IN", txt2)
        end
    else
        @info "skipping invoice render test (quarto/pdftotext missing)"
    end
end

@testset "invoice email points replicators to the JPE admin contact" begin
    tab = DataFrame(case_id = ["JPE-X-1-R1"], hours = [2.0])
    body = mktemp() do path, io
        redirect_stdout(io) do
            JPE.gmail_send_invoice("Ann", "ann@example.com", tab, 1.5, 25.0, 1.1765,
                                   "INV-2600001"; send = false, attachments = ["x.qmd"])
        end
        close(io)
        read(path, String)
    end
    @test occursin("send the resulting PDF to the JPE admin contact at $(JPE.jpe_admin_email())", body)
    @test !occursin("send me", body)
    qmd = JPE.replicator_invoice_qmd(; fullname = "Ann B", email = "ann@example.com",
        invoice_number = 2600001, date = Date(2026, 12, 23),
        period_start = Date(2026, 9, 15), period_end = Date(2026, 12, 23), jobs = DataFrame(case_id = ["JPE-X-1-R1"], hours = [2.0],
        date_completed_repl = [Date(2026, 12, 1)]), rate = 25.0, EUR2USD = 1.1765)
    @test occursin("to the JPE admin contact: $(JPE.jpe_admin_email())", qmd)
end
