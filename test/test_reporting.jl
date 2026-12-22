@testset "quarter_bounds" begin
    @test JPE.quarter_bounds("2026-Q1") == (Date(2026,1,1), Date(2026,3,31))
    @test JPE.quarter_bounds("2026-Q2") == (Date(2026,4,1), Date(2026,6,30))
    @test JPE.quarter_bounds("2026-Q3") == (Date(2026,7,1), Date(2026,9,30))
    @test JPE.quarter_bounds("2026-Q4") == (Date(2026,10,1), Date(2026,12,31))
end

@testset "replicator_hours_worked / billed tracking" begin
    with_jpe_test_db(seed = false) do
        JPE.robust_db_operation() do con
            # single-replicator iteration, completed early in Q3 (before a Sept-20 cutoff)
            DBInterface.execute(con, """
                INSERT INTO iterations (
                    paper_id, journal, paper_slug, round,
                    replicator1, hours1,
                    date_assigned_repl, date_completed_repl, comments
                ) VALUES (
                    '77777701', 'JPE', 'Author-77777701', 1,
                    'rep1@example.com', 3.0,
                    '2026-09-01', '2026-09-15', NULL
                )
            """)
            # single-replicator iteration, completed late in Q3 (after the cutoff)
            DBInterface.execute(con, """
                INSERT INTO iterations (
                    paper_id, journal, paper_slug, round,
                    replicator1, hours1,
                    date_assigned_repl, date_completed_repl, comments
                ) VALUES (
                    '77777702', 'JPE', 'Author-77777702', 1,
                    'rep1@example.com', 2.0,
                    '2026-09-01', '2026-09-25', NULL
                )
            """)
            # two-replicator iteration
            DBInterface.execute(con, """
                INSERT INTO iterations (
                    paper_id, journal, paper_slug, round,
                    replicator1, hours1, replicator2, hours2,
                    date_assigned_repl, date_completed_repl, comments
                ) VALUES (
                    '77777703', 'JPE', 'Author-77777703', 1,
                    'rep1@example.com', 1.5, 'rep2@example.com', 2.5,
                    '2026-09-01', '2026-09-10', NULL
                )
            """)
        end

        h = JPE.replicator_hours_worked()
        @test nrow(h) == 4  # 2 single + 1 two-replicator split into 2 rows
        @test all(hasproperty(h, c) for c in (:paper_id, :round, :billed_at, :billed_period))
        @test all(ismissing, h.billed_at)

        early_start, early_end = Date(2026,7,1), Date(2026,9,20)
        late_start, late_end   = Date(2026,9,21), Date(2026,9,30)

        early = JPE._billable_hours(h, early_start, early_end)
        @test Set(early.paper_id) == Set(["77777701", "77777703"])

        late = JPE._billable_hours(h, late_start, late_end)
        @test Set(late.paper_id) == Set(["77777702"])

        # mark the early batch as billed and confirm it's excluded from a rerun
        for row in eachrow(early)
            JPE.db_mark_billed!(row.paper_id, row.round, "2026-Q3-early")
        end

        h2 = JPE.replicator_hours_worked()
        billed_rows = subset(h2, :paper_id => ByRow(in(["77777701", "77777703"])))
        @test all(!ismissing, billed_rows.billed_at)
        @test all(==("2026-Q3-early"), billed_rows.billed_period)

        unbilled_rows = subset(h2, :paper_id => ByRow(==("77777702")))
        @test all(ismissing, unbilled_rows.billed_at)

        # a full-quarter rerun skips the already-billed rows by default
        full_quarter = JPE._billable_hours(h2, Date(2026,7,1), Date(2026,9,30))
        @test Set(full_quarter.paper_id) == Set(["77777702"])

        # force_rebill=true brings everything back
        forced = JPE._billable_hours(h2, Date(2026,7,1), Date(2026,9,30); force_rebill = true)
        @test Set(forced.paper_id) == Set(["77777701", "77777702", "77777703"])
    end
end

@testset "dv_published_metrics_report" begin
    with_jpe_test_db(seed = false) do
        JPE.robust_db_operation() do con
            # published package with a real, known doi (used elsewhere in the
            # codebase as the dv_get_dataset_metadata docstring example)
            DBInterface.execute(con, """
                INSERT INTO papers (
                    paper_id, journal, paper_slug, status, doi, date_published
                ) VALUES (
                    '77777704', 'JPE', 'Author-77777704', 'published_package',
                    'doi:10.7910/DVN/VXR3XB', '2024-01-01'
                )
            """)
            # published package with no doi yet — should be excluded
            DBInterface.execute(con, """
                INSERT INTO papers (
                    paper_id, journal, paper_slug, status, doi, date_published
                ) VALUES (
                    '77777705', 'JPE', 'Author-77777705', 'published_package',
                    NULL, '2024-01-01'
                )
            """)
            # unpublished package with a doi — should be excluded
            DBInterface.execute(con, """
                INSERT INTO papers (
                    paper_id, journal, paper_slug, status, doi
                ) VALUES (
                    '77777706', 'JPE', 'Author-77777706', 'with_replicator',
                    'doi:10.7910/DVN/VXR3XB'
                )
            """)
        end

        df = JPE.dv_published_metrics_report()
        @test nrow(df) == 1
        @test df[1, :paper_id] == "77777704"
        @test all(hasproperty(df, c) for c in (:paper_id, :paper_slug, :doi, :date_published, :views, :views_unique, :downloads, :downloads_unique, :views_retry_ratio, :downloads_retry_ratio))
        @test df[1, :views] isa Integer
        @test df[1, :views_unique] isa Integer
        @test df[1, :downloads] isa Integer
        @test df[1, :downloads_unique] isa Integer
        @test df[1, :views] > 0
        @test df[1, :views_unique] > 0
        @test df[1, :downloads] > 0
        @test df[1, :downloads_unique] > 0
        @test df[1, :views_unique] <= df[1, :views]
        @test df[1, :downloads_unique] <= df[1, :downloads]
        @test df[1, :views_retry_ratio] ≈ df[1, :views] / df[1, :views_unique] atol = 0.05
        @test df[1, :downloads_retry_ratio] ≈ df[1, :downloads] / df[1, :downloads_unique] atol = 0.05
        @test df[1, :views_retry_ratio] >= 1.0
        @test df[1, :downloads_retry_ratio] >= 1.0
    end
end

@testset "_dv_retry_ratio" begin
    @test JPE._dv_retry_ratio(100, 20) == 5.0
    @test ismissing(JPE._dv_retry_ratio(missing, 20))
    @test ismissing(JPE._dv_retry_ratio(100, missing))
    @test ismissing(JPE._dv_retry_ratio(0, 0))
end

@testset "reassign: archived hours stay billable to the outgoing replicator" begin
    with_jpe_test_db(seed = false) do
        JPE.robust_db_operation() do con
            DBInterface.execute(con, """
                INSERT INTO iterations (
                    paper_id, journal, paper_slug, round,
                    replicator1, hours1, date_assigned_repl, date_completed_repl, is_success, comments
                ) VALUES (
                    '77777710', 'JPE', 'Author-77777710', 1,
                    'old@example.com', 2.6, '2026-12-01', '2026-12-03', false, NULL
                )
            """)
            DBInterface.execute(con, """
                INSERT INTO reports (paper_id, round, timestamp, email_of_replicator_1, hours_replicator_1, is_success)
                VALUES ('77777710', 1, '2026-12-03 20:47:08', 'old@example.com', 2.6, false)
            """)

            # reassignment: outgoing hours archived, live row reset and handed to the new replicator
            n = JPE.archive_replicator_hours!(con, "77777710", 1, "old@example.com", missing)
            @test n == 1
            DBInterface.execute(con, """
                UPDATE iterations SET replicator1 = 'new@example.com', date_assigned_repl = '2026-12-12'
                WHERE paper_id = '77777710' AND round = 1
            """)
        end

        it = JPE.db_filter_iteration("77777710", 1)
        @test ismissing(it[1, :hours1])
        @test ismissing(it[1, :date_completed_repl])
        @test it[1, :replicator1] == "new@example.com"

        # the stale report of the old replicator must not be re-processed over the reassignment
        @test nrow(JPE.reports_to_process()) == 0

        # old replicator is billable for 2.6h, new one has nothing yet
        h = JPE.replicator_hours_worked()
        @test nrow(h) == 1
        @test h.replicator[1] == "old@example.com"
        @test h.hours[1] == 2.6
        @test h.source[1] == "prior"
        @test JPE.paper_total_hours("77777710") == 2.6

        # billing marks the archived row only, and it is skipped on rerun
        JPE.db_mark_prior_billed!("77777710", 1, "old@example.com", "2026-Q4")
        h2 = JPE.replicator_hours_worked()
        @test !ismissing(h2.billed_at[1]) && h2.billed_period[1] == "2026-Q4"
        @test nrow(JPE._billable_hours(h2, Date(2026,10,1), Date(2026,12,31))) == 0

        # new replicator files a later report for the same paper/round: it is picked up
        JPE.robust_db_operation() do con
            DBInterface.execute(con, """
                INSERT INTO reports (paper_id, round, timestamp, email_of_replicator_1, hours_replicator_1, is_success)
                VALUES ('77777710', 1, '2026-12-14 10:00:00', 'new@example.com', 1.0, true)
            """)
        end
        tp = JPE.reports_to_process()
        @test nrow(tp) == 1 && tp.email_of_replicator_1[1] == "new@example.com"

        # no hours logged: archiving is a no-op
        @test JPE.robust_db_operation(con -> JPE.archive_replicator_hours!(con, "77777710", 1, "new@example.com", missing)) == 0
    end
end

@testset "replicator_next_invoice" begin
    df = DataFrame(email = ["a@x", "b@x", "new1@x", "new2@x"],
                   invoice = Union{Missing,String}["INV-2520005", "INV-2720009", missing, ""])
    @test JPE.replicator_next_invoice(df, "a@x") == (2, 2, 2520006)
    @test JPE.replicator_next_invoice(df, "b@x") == (3, 2, 2720010)
    # new replicators: fresh prefix above the highest in use, counter 0001, distinct per replicator
    @test JPE.replicator_next_invoice(df, "new1@x") == (4, 2, 2730001)
    @test JPE.replicator_next_invoice(df, "new2@x") == (5, 2, 2740001)
    @test df.invoice[3] == "INV-2730001"
    @test_throws ErrorException JPE.replicator_next_invoice(df, "nobody@x")
end
