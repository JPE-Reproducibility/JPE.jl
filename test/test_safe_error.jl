@testset "safe_error_summary - never leaks a subprocess environment" begin
    failure = try
        run(setenv(`false`, "SECRET_URL" => "https://secret.example"))
    catch e
        e
    end
    @test occursin("secret.example", sprint(showerror, failure))  # the hazard
    @test JPE.safe_error_summary(failure) == "command exited with code 1"
    @test JPE.safe_error_summary(ErrorException("Not logged in")) == "Not logged in"
    @test !occursin("secret.example", JPE.safe_error_summary(ArgumentError("https://secret.example")))
end

@testset "write_runner_script - failure reports use safe_error_summary" begin
    mktempdir() do repoloc
        JPE.write_runner_script(repoloc, ["__MACOSX"]; do_claims = true, do_crosscheck = true)
        content = read(joinpath(repoloc, "runner_precheck.jl"), String)
        parsed = Meta.parseall(content)
        @test !any(a -> a isa Expr && a.head in (:error, :incomplete), parsed.args)
        @test occursin("function safe_error_summary", content)
        @test count("**Failed**: \$(safe_error_summary(e))", content) == 2
        @test !occursin("**Failed**: \$e", content)
    end
end
