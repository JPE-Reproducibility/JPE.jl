

dbox_arrivals() = joinpath(dropbox(), "package-arrivals")

dbox_refresh_token() = py"refresh_token"()
dbox_get_user(to) = py"get_user_info"(to)

function dbox_link_at_path(path, dbox_token; expiry::Union{Int,Nothing}=nothing)
    try
        py"get_link_at_path"(path, dbox_token, expiry_days=expiry)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"get_link_at_path"(path, dbox_token, expiry_days=expiry)
        catch e2
            throw(e2)
        end
    end
end

function dbox_create_file_request(dest,title,token; deadline_days::Union{Int,Nothing}=nothing)
    try
        py"create_file_request"(token,title,dest,deadline_days=deadline_days)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"create_file_request"(token,title,dest,deadline_days=deadline_days)
        catch e2
            throw(e2)
        end
    end

end

function dbox_update_fr_deadline(id, token, deadline_days::Int)
    try
        py"update_file_request_deadline"(token,id,deadline_days)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"update_file_request_deadline"(token,id,deadline_days)
        catch e2
            throw(e2)
        end
    end
end

function dbox_delete_file_request(id, token)
    try
        py"cleanup_file_requests"(token,[id])
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"cleanup_file_requests"(token,[id])
        catch e2
            throw(e2)
        end
    end
end

function dbox_check_fr_pkg(journal,paperid,author,round)
    d = joinpath(ENV["JPE_DBOX_APPS"],journal,author * "-" * paperid,round,"replication-package")
    readdir(d)
end

function dbox_check_fr_paper(journal,paperid,author,round)
    d = joinpath(ENV["JPE_DBOX_APPS"],journal,author * "-" * paperid,round,"paper-appendices")
    readdir(d)
end

function dbox_fr_submit_time(token,dest)
    py"submission_time"(token,dest)
end

function dbox_fr_exists(token,dest)
    py"file_request_exists"(token,dest)
end

function dbox_fr_arrived(token,id)
    py"check_file_request_submissions"(token, id)
end

"""
Show the file requests and their status for all iterations of a given paper
"""
function dbox_fr_paper(paperID)
    i = @chain db_filter_iteration(paperID) begin
        select(:round, r"file_request_id")
        stack(Not(:round))
    end
    i.submitted_files .= 0
    for r in eachrow(i)
        r.submitted_files = dbox_fr_arrived(dbox_token, r.value)["file_count"]
    end
    println()
    @info "--- paper $paperID file requests status ----"
    i
end

"""
Show the file request urls and ids
"""
function dbox_fr_paper_urls(paperID)
    i = @chain db_filter_iteration(paperID) begin
        select(:round, r"file_request_id_", r"file_request_url_")
        stack(Not(:round))
    end
    return i
end


# check that files are downloaded if not trigger
function is_placeholder(filepath)
    # Check for FileProvider stub attribute
    try
        run(pipeline(`xattr -p com.apple.fileprovider.stubbed $filepath`, 
                     stdout=devnull, stderr=devnull))
        return true
    catch
        return false
    end
end

function dbox_ensure_downloaded(filepath)
    if is_placeholder(filepath)
        println("Downloading: $filepath")
        # Trigger download by reading the file
        open(filepath, "r") do io
            while !eof(io)
                read(io, min(1024*1024, bytesavailable(io)))
            end
        end
    end
end

function dbox_upload_text(path, text, token)
    try
        py"upload_text"(path, text, token)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"upload_text"(path, text, token)
        catch e2
            throw(e2)
        end
    end
end

function dbox_upload_file(local_path, dest_path, token)
    content = read(local_path)
    try
        py"upload_file"(dest_path, content, token)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"upload_file"(dest_path, content, token)
        catch e2
            throw(e2)
        end
    end
end

function dbox_download_via_password_link(url, password, token)
    try
        py"download_via_password_link"(url, password, token)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"download_via_password_link"(url, password, token)
        catch e2
            throw(e2)
        end
    end
end

function dbox_delete_path(path, token)
    try
        py"delete_dropbox_path"(path, token)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"delete_dropbox_path"(path, token)
        catch e2
            throw(e2)
        end
    end
end

function dbox_create_password_link(path, password, token)
    try
        py"create_password_protected_link"(path, password, token)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"create_password_protected_link"(path, password, token)
        catch e2
            throw(e2)
        end
    end
end

function dbox_revoke_link(url, token)
    try
        py"revoke_shared_link"(url, token)
    catch e1
        try
            @error "$e1"
            @info "refreshing dropbox token"
            dbox_set_token()
            py"revoke_shared_link"(url, token)
        catch e2
            throw(e2)
        end
    end
end

function dbox_get_folder_size(path)
    api_path = startswith(path, "/") ? path : "/" * path
    token = dbox_token
    @info "looking for $path"
    
    # List folder recursively
    response = HTTP.post(
        "https://api.dropboxapi.com/2/files/list_folder",
        ["Authorization" => "Bearer $token", "Content-Type" => "application/json"],
        JSON.json(Dict("path" => api_path, "recursive" => true))
    )
    
    data = JSON.parse(String(response.body); dicttype=Dict)
    
    total_size = 0
    for entry in data["entries"]
        if entry[".tag"] == "file"
            total_size += entry["size"]
        end
    end
    
    # Handle pagination if there are more results
    while get(data, "has_more", false)
        response = HTTP.post(
            "https://api.dropboxapi.com/2/files/list_folder/continue",
            ["Authorization" => "Bearer $token", "Content-Type" => "application/json"],
            JSON.json(Dict("cursor" => data["cursor"]))
        )
        
        data = JSON.parse(String(response.body); dicttype=Dict)
        
        for entry in data["entries"]
            if entry[".tag"] == "file"
                total_size += entry["size"]
            end
        end
    end
    
    return round(total_size / 1024^3,digits = 2)  # GB
end

function dbox_list_shared_links()
    token = dbox_token
    resp = HTTP.post(
        "https://api.dropboxapi.com/2/sharing/list_shared_links",
        ["Authorization" => "Bearer $token",
         "Content-Type" => "application/json"],
        "{}"
    )
    data = JSON.parse(String(resp.body); dicttype=Dict)
    for link in data["links"]
        println(link["url"])
        println("  path: ", get(link, "path_lower", "N/A"))
        println("  expires: ", get(link, "expires", "never"))
        println()
    end
    return data["links"]
end