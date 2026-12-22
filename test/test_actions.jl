@testset "local_dropbox_files" begin
    mktempdir() do d
        @test JPE.local_dropbox_files(d) == String[]
        @test JPE.local_dropbox_files(joinpath(d, "does-not-exist")) == String[]

        touch(joinpath(d, ".DS_Store"))
        @test JPE.local_dropbox_files(d) == String[]

        touch(joinpath(d, "package.zip"))
        @test JPE.local_dropbox_files(d) == ["package.zip"]
    end
end

@testset "replicator_available" begin
    rs = DataFrame(
        :email => ["a@example.com", "b@example.com", "c@example.com"],
        :name => ["A", "B", "C"],
        Symbol("can_take_+1_package") => ["Yes", "No", missing],
    )

    @test JPE.replicator_available(rs, "a@example.com") == true
    @test JPE.replicator_available(rs, "b@example.com") == false
    @test JPE.replicator_available(rs, "c@example.com") == false
    @test JPE.replicator_available(rs, "nobody@example.com") == false
end

@testset "dispatch_remote_replication" begin

    token = JPE.dbox_token
    tag = "dispatch-rr-$(rand(UInt32))"
    pkg_path = "/testing/$tag/1/replication-package"

    upload_id = nothing
    download_url = nothing

    old_test_env = get(ENV, "JPE_TEST", nothing)
    ENV["JPE_TEST"] = "1"  # redirect any email sends to the DE's own address

    try
        # seed a fake but shareable dropbox folder for the "download" link
        JPE.dbox_upload_text(joinpath(pkg_path, "dummy.txt"), "hello from $tag", token)

        with_jpe_test_db(seed = false) do
            today_str = string(Dates.today())
            JPE.robust_db_operation() do con
                DBInterface.execute(con, """
                    INSERT INTO papers (
                        paper_id, journal, title,
                        firstname_of_author, surname_of_author,
                        email_of_author, paper_slug, status, round,
                        gh_org_repo, github_url,
                        file_request_path,
                        is_confidential, share_confidential,
                        first_arrival_date, date_with_authors,
                        comments
                    ) VALUES (
                        '88888888', 'JPE-TEST', 'Dispatch Remote Replication Test',
                        'Testa', 'Author',
                        'testa.author@example.com', '$tag', 'with_replicator', 1,
                        'JPE-Reproducibility/JPE-Test-88888888',
                        'https://github.com/org/repo',
                        '$pkg_path',
                        false, false,
                        '$today_str', '$today_str',
                        '[TEST]'
                    )
                """)
                DBInterface.execute(con, """
                    INSERT INTO iterations (
                        paper_id, journal, title,
                        firstname_of_author, surname_of_author,
                        email_of_author, paper_slug, round,
                        gh_org_repo, github_url,
                        replicator1,
                        file_request_path,
                        is_confidential, share_confidential,
                        first_arrival_date, date_with_authors,
                        comments
                    ) VALUES (
                        '88888888', 'JPE-TEST', 'Dispatch Remote Replication Test',
                        'Testa', 'Author',
                        'testa.author@example.com', '$tag', 1,
                        'JPE-Reproducibility/JPE-Test-88888888',
                        'https://github.com/org/repo',
                        'repl_dispatch_test@example.com',
                        '$pkg_path',
                        false, false,
                        '$today_str', '$today_str',
                        '[TEST]'
                    )
                """)
            end

            # --- first dispatch: creates a new upload file request ---
            res1 = JPE.dispatch_remote_replication("88888888"; deadline_days = 5)
            @test startswith(res1.upload_url, "https://")
            @test startswith(res1.download_url, "https://")

            it1 = JPE.db_filter_iteration("88888888", 1)
            @test !ismissing(it1[1, :replicator_upload_id])
            @test it1[1, :replicator_upload_url] == res1.upload_url
            upload_id = it1[1, :replicator_upload_id]

            # --- second dispatch: reuses the same upload link, just resets deadline ---
            # note: download link is revoked + recreated on every dispatch, so
            # res1.download_url is dead after this call — only res2's is live.
            res2 = JPE.dispatch_remote_replication("88888888"; deadline_days = 7)
            @test res2.upload_url == res1.upload_url
            download_url = res2.download_url

            it2 = JPE.db_filter_iteration("88888888", 1)
            @test it2[1, :replicator_upload_id] == upload_id
        end

    finally
        if !isnothing(upload_id)
            try
                JPE.dbox_delete_file_request(upload_id, token)
            catch e
                @warn "Could not delete test file request" exception=e
            end
        end
        if !isnothing(download_url)
            try
                JPE.dbox_revoke_link(download_url, token)
            catch e
                @warn "Could not revoke test download link" exception=e
            end
        end
        try
            JPE.dbox_delete_path("/testing/$tag", token)
        catch e
            @warn "Could not delete test dropbox folder" exception=e
        end
        if isnothing(old_test_env)
            delete!(ENV, "JPE_TEST")
        else
            ENV["JPE_TEST"] = old_test_env
        end
    end

end

@testset "gh-runner run status reporting" begin
    # parse_gh_run_info: output of gh_last_run_info's jq filter
    r = JPE.parse_gh_run_info("queued 2026-12-21T09:18:22Z")
    @test r.status == "queued"
    @test r.created_at == DateTime(2026, 12, 21, 9, 18, 22)
    @test JPE.parse_gh_run_info("").status == "none"
    @test JPE.parse_gh_run_info("null null").status == "none"
    @test JPE.parse_gh_run_info("in_progress").created_at === nothing

    t0 = DateTime(2026, 12, 21, 9, 0, 0)
    msg(status, created; now = t0 + Hour(8)) = JPE.gh_runner_pending_message("X round 1", status, created; now = now)

    # queued for 8h -> runner offline warning
    lvl, m = msg("queued", t0)
    @test lvl == :warn
    @test occursin("queued (created 8.0h ago)", m) && occursin("runner offline", m)

    # queued only 10 minutes -> info, no offline claim
    lvl, m = msg("queued", t0; now = t0 + Minute(10))
    @test lvl == :info
    @test !occursin("offline", m)

    @test msg("in_progress", t0)[1] == :info
    @test msg("queued", nothing)[1] == :info

    # completed but package not on branch -> failed push etc.
    lvl, m = msg("completed", t0)
    @test lvl == :warn && occursin("failed push", m)

    @test msg("unknown", nothing)[1] == :warn
end

@testset "gh-runner pending message: busy runner is not offline" begin
    t0 = DateTime(2026, 12, 21, 9, 0, 0)
    lvl, m = JPE.gh_runner_pending_message("X round 1", "queued", t0; runner_busy = true, now = t0 + Hour(8))
    @test lvl == :info
    @test occursin("busy", m) && !occursin("offline", m)
    # not busy: same wait is flagged
    @test JPE.gh_runner_pending_message("X round 1", "queued", t0; runner_busy = false, now = t0 + Hour(8))[1] == :warn
end

@testset "large_file_guard_sh keeps >limit files out of the commit" begin
    sh = JPE.large_file_guard_sh()
    @test occursin("-size +95M", sh) && occursin(".git/info/exclude", sh)
    mktempdir() do d
        run(Cmd(`git init -q`; dir = d))
        mkpath(joinpath(d, "replication-package", "plus", "v"))
        mkpath(joinpath(d, "generated"))
        big = joinpath(d, "replication-package", "plus", "v", "vtf99.mmat")
        open(io -> truncate(io, 96 * 1024^2), big, "w")          # sparse, 96 MiB
        bigforced = joinpath(d, "replication-package", "data", "big.dta")
        mkpath(dirname(bigforced)); open(io -> truncate(io, 96 * 1024^2), bigforced, "w")
        write(joinpath(d, "replication-package", "main.do"), "display 1\n")
        write(joinpath(d, ".gitignore"), "*.dta\n")
        write(joinpath(d, "generated", "force-add-files.txt"), "replication-package/data/big.dta\n")
        out = read(Cmd(`sh -c $sh`; dir = d), String)
        staged = split(read(Cmd(`git diff --cached --name-only`; dir = d), String))
        @test "replication-package/main.do" in staged
        @test !("replication-package/plus/v/vtf99.mmat" in staged)
        @test !("replication-package/data/big.dta" in staged)
        @test occursin("skipping large file: /replication-package/plus/v/vtf99.mmat", out)
    end
    # smaller limit picks up smaller files
    @test occursin("-size +1M", JPE.large_file_guard_sh(limit_mb = 1))
end
