"create a throwaway demo.dataverse.org dataset for integration tests; returns its persistentId"
function _dv_test_dataset(base_url, headers)
    dataset_metadata = Dict(
        "datasetVersion" => Dict("metadataBlocks" => Dict("citation" => Dict("fields" => [
            Dict("typeName" => "title", "typeClass" => "primitive", "multiple" => false, "value" => "JPE.jl test dataset"),
            Dict("typeName" => "author", "typeClass" => "compound", "multiple" => true,
                "value" => [Dict("authorName" => Dict("typeName" => "authorName", "typeClass" => "primitive", "multiple" => false, "value" => "JPE.jl CI"))]),
            Dict("typeName" => "datasetContact", "typeClass" => "compound", "multiple" => true,
                "value" => [Dict(
                    "datasetContactName" => Dict("typeName" => "datasetContactName", "typeClass" => "primitive", "multiple" => false, "value" => "JPE.jl CI"),
                    "datasetContactEmail" => Dict("typeName" => "datasetContactEmail", "typeClass" => "primitive", "multiple" => false, "value" => "jpe.dataeditor@gmail.com"),
                )]),
            Dict("typeName" => "dsDescription", "typeClass" => "compound", "multiple" => true,
                "value" => [Dict("dsDescriptionValue" => Dict("typeName" => "dsDescriptionValue", "typeClass" => "primitive", "multiple" => false, "value" => "Ephemeral test fixture."))]),
            Dict("typeName" => "subject", "typeClass" => "controlledVocabulary", "multiple" => true, "value" => ["Other"]),
        ])))
    )
    resp = HTTP.post("$base_url/api/dataverses/demo/datasets", headers, JSON.json(dataset_metadata); status_exception = false)
    @test resp.status == 201
    JSON.parse(String(resp.body))["data"]["persistentId"]
end

@testset "dv_replace_files (demo.dataverse.org)" begin
    if !haskey(ENV, "DV_DEMO_API")
        @info "Skipping dv_replace_files integration test — set DV_DEMO_API to enable."
    else
        base_url = JPE.dvdemoserver()
        api_token = JPE.dvdemotoken()
        headers = Dict("X-Dataverse-key" => api_token)
        doi = _dv_test_dataset(base_url, headers)

        form = HTTP.Form(Dict(
            "file" => HTTP.Multipart("original.txt", IOBuffer("original\n"), "text/plain"),
            "jsonData" => JSON.json(Dict("description" => "original", "directoryLabel" => "code/subdir", "categories" => ["Data"])),
        ))
        upload = HTTP.post("$base_url/api/datasets/:persistentId/add?persistentId=$doi", headers, form; status_exception = false, retry = false)
        @test upload.status == 200

        tmpfile = joinpath(mktempdir(), "replacement.txt")
        write(tmpfile, "replaced by test\n")

        # dry run resolves correctly and writes nothing
        plan = JPE.dv_replace_files(doi, Dict("original.txt" => tmpfile); dry_run = true, base_url = base_url, api_token = api_token)
        @test plan[1, :status] == "ok"
        @test plan[1, :directory_label] == "code/subdir"

        # real replace preserves directoryLabel/description/categories and verifies md5
        plan2 = JPE.dv_replace_files(doi, Dict("original.txt" => tmpfile); dry_run = false, base_url = base_url, api_token = api_token)
        @test plan2[1, :result] == "ok"
        @test plan2[1, :directory_label_verified] === true
        @test plan2[1, :md5_verified] === true

        # unresolvable filename is reported, not attempted
        bad = JPE.dv_replace_files(doi, Dict("does_not_exist.txt" => tmpfile); base_url = base_url, api_token = api_token)
        @test bad[1, :status] == "not found in dataset"
    end
end

@testset "dv_add_files (demo.dataverse.org)" begin
    if !haskey(ENV, "DV_DEMO_API")
        @info "Skipping dv_add_files integration test — set DV_DEMO_API to enable."
    else
        base_url = JPE.dvdemoserver()
        api_token = JPE.dvdemotoken()
        headers = Dict("X-Dataverse-key" => api_token)
        doi = _dv_test_dataset(base_url, headers)

        form = HTTP.Form(Dict(
            "file" => HTTP.Multipart("existing.txt", IOBuffer("already here\n"), "text/plain"),
            "jsonData" => JSON.json(Dict("description" => "existing", "directoryLabel" => "code")),
        ))
        upload = HTTP.post("$base_url/api/datasets/:persistentId/add?persistentId=$doi", headers, form; status_exception = false, retry = false)
        @test upload.status == 200

        tmpfile = joinpath(mktempdir(), "brand_new.txt")
        write(tmpfile, "genuinely new content\n")

        # dry run resolves correctly and writes nothing
        plan = JPE.dv_add_files(doi, Dict("outputs/brand_new.txt" => tmpfile); dry_run = true, base_url = base_url, api_token = api_token)
        @test plan[1, :status] == "ok"
        @test plan[1, :directory_label] == "outputs"
        @test plan[1, :filename] == "brand_new.txt"

        # real add lands with correct directoryLabel and a verified checksum.
        # demo.dataverse.org hashes with SHA-256, not MD5, so :md5_verified
        # reflects whatever algorithm the instance reports (see
        # dv_file_checksum) rather than an MD5 specifically.
        plan2 = JPE.dv_add_files(doi, Dict("outputs/brand_new.txt" => tmpfile); dry_run = false, base_url = base_url, api_token = api_token)
        @test plan2[1, :result] == "ok"
        @test plan2[1, :directory_label_verified] === true
        @test plan2[1, :md5_verified] === true

        # refuses to duplicate a path that already exists — points to dv_replace_files instead
        dupe = JPE.dv_add_files(doi, Dict("code/existing.txt" => tmpfile); base_url = base_url, api_token = api_token)
        @test occursin("already exists", dupe[1, :status])
    end
end

# ---------------------------------------------------------------------------
# Checksum handling — pure unit tests, no network.
#
# These exist because every dataFile["md5"] lookup in dataverse.jl used to
# assume the flat MD5 field. Dataverse only emits that when the installation
# hashes with MD5; demo.dataverse.org returns
# checksum = {"type" => "SHA-256", ...} and no md5 at all, which threw
# KeyError("md5") from dv_get_file_list / _dv_resolve_replacements.
# ---------------------------------------------------------------------------

@testset "dv_file_checksum" begin
    # MD5 installation: flat field present, used as-is
    @test JPE.dv_file_checksum(Dict("id" => 1, "md5" => "abc123")) == ("MD5", "abc123")

    # non-MD5 installation: nested checksum object, no flat md5
    nested = Dict("id" => 2, "checksum" => Dict("type" => "SHA-256", "value" => "deadbeef"))
    @test JPE.dv_file_checksum(nested) == ("SHA-256", "deadbeef")

    # flat md5 wins when (improbably) both are present — it's what older
    # callers were comparing against
    both = Dict("id" => 3, "md5" => "flat", "checksum" => Dict("type" => "SHA-256", "value" => "nested"))
    @test JPE.dv_file_checksum(both) == ("MD5", "flat")

    # neither: error naming the file rather than a bare KeyError
    @test_throws ErrorException JPE.dv_file_checksum(Dict("id" => 4))

    # Real API responses arrive as JSON.Object, not Dict -- annotating this
    # ::Dict typechecks fine against literals here but MethodErrors against
    # every live response, which is exactly what happened first time round.
    live_shape = JSON.parse("""
        {"id": 5, "filename": "x.txt",
         "checksum": {"type": "SHA-256", "value": "cafe"}}
    """)
    @test !(live_shape isa Dict)
    @test live_shape isa AbstractDict
    @test JPE.dv_file_checksum(live_shape) == ("SHA-256", "cafe")
end

@testset "local_checksum" begin
    tmp = joinpath(mktempdir(), "payload.txt")
    write(tmp, "probe\n")

    # known digests for the 6 bytes "probe\n"
    @test JPE.local_checksum(tmp, "MD5")     == bytes2hex(JPE.md5(read(tmp)))
    @test JPE.local_checksum(tmp, "SHA-1")   == bytes2hex(JPE.sha1(read(tmp)))
    @test JPE.local_checksum(tmp, "SHA-256") == bytes2hex(JPE.sha256(read(tmp)))
    @test JPE.local_checksum(tmp, "SHA-512") == bytes2hex(JPE.sha512(read(tmp)))

    # the SHA-256 of "probe\n" as returned by demo.dataverse.org, pinned so a
    # wiring mistake that silently hashed the wrong algorithm is caught
    @test JPE.local_checksum(tmp, "SHA-256") ==
          "25be323556dad377abb57fe7ec8c4b99a6527f488dda28d0c9b686528659c909"

    # unsupported algorithm errors instead of returning a never-matching digest
    @test_throws ErrorException JPE.local_checksum(tmp, "CRC32")
end

@testset "dv_checksum_algorithm" begin
    one_algo = [(filename = "a", filesize = 1, md5 = "x", checksum_type = "SHA-256"),
                (filename = "b", filesize = 2, md5 = "y", checksum_type = "SHA-256")]
    @test JPE.dv_checksum_algorithm(one_algo) == "SHA-256"

    # a mixed dataset would otherwise compare digests of different kinds and
    # report every file as a mismatch
    mixed = [(filename = "a", filesize = 1, md5 = "x", checksum_type = "SHA-256"),
             (filename = "b", filesize = 2, md5 = "y", checksum_type = "MD5")]
    @test_throws ErrorException JPE.dv_checksum_algorithm(mixed)
end

@testset "dv_get_file_list - both checksum shapes" begin
    meta = Dict("files" => [
        Dict("dataFile" => Dict("id" => 1, "filename" => "old.txt", "filesize" => 10, "md5" => "abc")),
    ])
    fl = JPE.dv_get_file_list(meta)
    @test fl[1].md5 == "abc"
    @test fl[1].checksum_type == "MD5"

    meta2 = Dict("files" => [
        Dict("dataFile" => Dict("id" => 2, "filename" => "new.txt", "filesize" => 20,
                                "checksum" => Dict("type" => "SHA-256", "value" => "def"))),
    ])
    fl2 = JPE.dv_get_file_list(meta2)
    @test fl2[1].md5 == "def"
    @test fl2[1].checksum_type == "SHA-256"
end
