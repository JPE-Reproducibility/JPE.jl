

JO_email() = haskey(ENV,"JPE_TEST") ? "florian.oswald@unito.it" : "jpe@press.uchicago.edu"
"JPE office contact who receives replicator invoices (also printed on the invoice itself)"
jpe_admin_email() = "amymarie@uchicago.edu"
journal_manager_email() = haskey(ENV,"JPE_TEST") ? "florian.oswald@unito.it" : "cfritsch@uchicago.edu"
author_email(mail::String) = haskey(ENV,"JPE_TEST") ? "florian.oswald@unito.it" : mail

function gmail_assign(first1,email1,caseID,download_url, repo_url; first2 = nothing,email2 = nothing,back = false, checklist_url = nothing)
    subject = if back
        "The JPE package $caseID is back"
    else
        "I assigned you the $caseID package"
    end
    to = isnothing(email2) ? [author_email(email1)] : [author_email(email1), author_email(email2)]
    body = gmail_assign_body(first1,caseID,download_url,repo_url,first2 = first2, back = back, checklist_url = checklist_url)
    gmail_send(
        to,
        subject,
        body,
        []
    )
end


function gmail_assign_body(first1,caseID,download_url, repo_url; first2 = nothing,back = false, checklist_url = nothing)

    deadline = Dates.format(today() + Day(10), dateformat"d U Y")

    repnames = isnothing(first2) ? first1 : string(first1," and ",first2)

    checklist_row = isnothing(checklist_url) ? "" : """
        <tr>
            <td width="20%">Replicator Checklist</td>
            <td>$(checklist_url)</td>
        </tr>
    """

    m1 = if !back
        """
        Hi $(repnames)!
        <br>
        <br>
        I assigned you the package $caseID.
        <br>
        <br>
                <h2>Getting Started with Report 👩🏽‍💻🧑🏿‍💻</h2>

        Start with this table:
        <br>
        <br>
        
        <table border="1" cellpadding="4" cellspacing="0" width="100%">
        <tr>
            <td width="20%">Case ID</td>
            <td>$(caseID)</td>
        </tr>
        <tr>
            <td width="20%">Full Package Download Link. Expires in 10 days!</td>
            <td>$(download_url)</td>
        </tr>
        <tr>
            <td width="20%">git repo</td>
            <td>$(repo_url)</td>
        </tr>
        <tr>
            <td width="20%">Report Form</td>
            <td>https://forms.gle/u9Mp87shmZc94gzT9</td>
        </tr>
        <tr>
            <td width="20%">Deadline</td>
            <td>$(deadline)</td>
        </tr>
        $(checklist_row)
        </table>
        """
    else
        """
        Hi $(repnames)!
        <br>
        <br>
        The $caseID package is back for the next round.
        <br>
        <br>
                <h2>Continuing with this package 👩🏽‍💻🧑🏿‍💻</h2>

        Everything is the same:
        <br>
        <br>
        
        <table border="1" cellpadding="4" cellspacing="0" width="100%">
        <tr>
            <td width="20%">Case ID</td>
            <td>$(caseID)</td>
        </tr>
        <tr>
            <td width="20%">Full Package Download Link. Expires in 10 days!</td>
            <td>$(download_url)</td>
        </tr>
        <tr>
            <td width="20%">git repo <i> caution with branch</i></td>
            <td>$(repo_url)</td>
        </tr>
        <tr>
            <td width="20%">Report Form</td>
            <td>https://forms.gle/u9Mp87shmZc94gzT9</td>
        </tr>
        <tr>
            <td width="20%">Deadline</td>
            <td>$(deadline)</td>
        </tr>
        $(checklist_row)
        </table>
        """
    end

    checklist_note = isnothing(checklist_url) ? "" : """
        <br>
        I also generated a <a href="$(checklist_url)">replicator checklist</a> summarizing what our automated checks (README review, claims-vs-package crosscheck, referee review) flagged for this paper. It's only meant to help you get started faster -- it is <b>not</b> a substitute for your own review, and please don't just copy-paste its contents into your report.
        <br>
    """

    m2 = """

      
        <br>
        Go to the git repo and look at the readme, which contains step by step instructions.
        $(checklist_note)
        <h2>Report Submission 🗒️</h2>

        <ol>
        <li>You must edit the <code>.qmd</code> in the git repo, and compile it locally to pdf format. I recommend using the typst engine inside quarto, works much better than latex.</li>
        <li>Once you have the report compiled, committed, and pushed back to the remote, you <b>must</b> fill out this online form: https://forms.gle/u9Mp87shmZc94gzT9. <i>This will determine the amount of time (days) you spent on this, so until you submit the form, you keep wasting days</i>. Also, it is where you log your hours, so no submitted form, no money.
        </li>
        </ol>

        <h2>Deadline ⏰</h2>

        As usual, we aim for your report to arrive within the next 10 days, i.e. by $(deadline). Notice the dropbox link expires by that date.


        <h2>Warning ⚠️</h2>


        ⚠️ Do not forward or otherwise share the content in this email. You are bound by a confidentiality agreement with the University of Chicago - and I trust you, so don't let me down.
        <br>
        <br>

        <h2>Help?</h2>

        Don't hesitate to reach out on slack for any ongoing issues with the replication. Let's talk about computational requirements there etc.
        <br>
        <br>
        Thanks for your help with this package!
        <br>
        <br>
        Florian
        """
    string(m1,m2,signature())

end



function gmail_remote_replication(author_first,author_email1,rep_first,rep_email1,caseID,download_url,repo_url,upload_url; author_first2 = nothing,author_email2 = nothing,rep_first2 = nothing,rep_email2 = nothing,draft = true)

    author_names = isnothing(author_first2) ? author_first : string(author_first," and ",author_first2)
    rep_names = isnothing(rep_first2) ? rep_first : string(rep_first," and ",rep_first2)

    to = [author_email(author_email1)]
    isnothing(author_email2) || push!(to, author_email(author_email2))
    push!(to, author_email(rep_email1))
    isnothing(rep_email2) || push!(to, author_email(rep_email2))

    body = gmail_remote_replication_body(author_names,rep_names,caseID,download_url,repo_url,upload_url)
    subject = "Remote Replication Instructions for $caseID"

    if draft
        gmail_draft(to,subject,body,[])
    else
        gmail_send(to,subject,body,[])
    end
end

function gmail_remote_replication_body(author_names,rep_names,caseID,download_url,repo_url,upload_url)
    """
    Dear $author_names and $rep_names,
    <br>
    <br>
    Since the confidential data for $caseID cannot be shared physically with the Data Editor, we will perform a <b>remote replication</b>: the replicator will connect to the author's machine via screen sharing (zoom, webex, teams or similar) and reproduce the results there, without ever taking possession of the data. Please read the full protocol here before we schedule this: <a href="https://jpedataeditor.github.io/remote-protocol.html">https://jpedataeditor.github.io/remote-protocol.html</a>.

    <br>
    <br>

    <table border="1" cellpadding="4" cellspacing="0" width="100%">
    <tr>
        <td width="20%">Case ID</td>
        <td>$(caseID)</td>
    </tr>
    <tr>
        <td width="20%">Author(s)</td>
        <td>$(author_names)</td>
    </tr>
    <tr>
        <td width="20%">Replicator(s)</td>
        <td>$(rep_names)</td>
    </tr>
    <tr>
        <td width="20%">Replication package (JPE-Dropbox)</td>
        <td>$(download_url)</td>
    </tr>
    <tr>
        <td width="20%">git repo</td>
        <td>$(repo_url)</td>
    </tr>
    <tr>
        <td width="20%">Upload results here (JPE-upload-link)</td>
        <td>$(upload_url)</td>
    </tr>
    </table>

    <br>
    <br>

    Please don't hesitate to reach out with any questions. If all is clear to you, please start by proposing some suitable time slots in response to this email.
    <br>
    <br>
    Best wishes,<br>
    Florian
    """ * signature()
end


function gmail_send_invoice(first,email,invoicetable,capped,rate,EUR2USD,invoice; send = true, attachments = [])
    rateUSD = invoice_rate_usd(rate, EUR2USD)
    subject = "Your JPE Invoice details"

    # Custom styled HTML table
    table_html = sprint((io, df) -> show(io, MIME("text/html"), df, eltypes=false,max_column_width = "200px", show_row_number = false, summary = false,linebreaks = true,), invoicetable)
    
    to = email
    body = """
        Hi $(first)!
        <br>
        <br>
        Here are your invoicing details
        <br>
        <br>
        $(table_html)
        <br>
        Please let me know if there is anything wrong with that. You can bill $(Float64(sum(invoicetable.hours))) hours during this quarter at a rate of $(rate) Euros per hour (i.e. $(rateUSD) USD per hour). I am using today's exchange rate found on wise.com of 1 EUR = $(round(EUR2USD,digits = 2)) USD.
        <br>
        <br>
        You should now fill in your invoice number: $invoice and the amount in USD: $(invoice_amount_usd(sum(invoicetable.hours), rate, EUR2USD)).$(isempty(attachments) ? "" : " I attach a pre-filled invoice as a Quarto file: please add your address at the top of the file, check the details, render it with <code>quarto render</code> and send the resulting PDF to the JPE admin contact at $(jpe_admin_email()).")
        <br>    
        <br>
        Thanks so much for your help with this project!
        <br>
        <br>
        Florian
        """
    body = body * signature()
    if send
        gmail_send(
            to,
            subject,
            body,
            attachments
        )
    else
        println(body)
    end
end


case_id(journal,author,ms,round) = string(journal,"-",author,"-",ms,"-R",round)

function gmail_g2g(first,paperID,title,email1,slug, data_statement ;email2 = nothing, draft = false)

    to_ = isnothing(email2) ? [author_email(email1)] : [author_email(email1), author_email(email2)]
    to = [to_...,  "jpe@press.uchicago.edu"]
    body = gmail_g2g_body(first,paperID,title,data_statement)
    if draft
        gmail_draft(
        to,
        "Reproducibility Checks for $(slug): Done.",
        body,
        []
    )
    else
        gmail_send(
            to,
            "Reproducibility Checks for $(slug): Done.",
            body,
            []
        )
    end
end

function gmail_g2g_body(first,paperID,title,data_statement)

    data_short = lstrip(
        replace(data_statement, r"\([^)]*\)" => "") # [^)]* matches any character except ), zero or more times (this is the content inside brackets)
    )

    m1 = """
    Dear $first,
    <br>
    <br>
    I am happy to tell you that your replication package for the paper titled \"$title\", with manuscript ID $paperID is good to go for me! 🚀
    <br>
    <br>
    Here are the next steps:   
    <br>

    <ol>
    <li>You must upload your package on the JPE dataverse. The instructions for this step are <a href="https://jpedataeditor.github.io/package.html#after-the-reproducibility-checks-are-completed-publish-your-package">here.</a></li>
    <li>The JPE journal office will follow up with instructions for preparing and submitting your final manuscript files.</li>
    </ol>
    🚨 It is of great importance that you do not modify the files in your submitted package anymore. We will check the final version of the package you sent us against what you will publish on dataverse in a very strict (and automated) fashion.
    Unless the files on dataverse are <i>exactly identical</i> to ours, this check will fail.
    Please <b>remove</b> the following items from your package before submitting it to dataverse:
    <br>
    <ol>
    <li>Any letter or communication for the Data Editor.</li>
    <li>Any confidential data which you do not intend to publish.</li>
    <li>Both the tex source and any compiled pdf versions of your actual paper - including those in the package is against copyright rules of the JPE (paper may only be distributed via JPE).</li>
    </ol>
    <br>

    🚨 Equally important, after you have successfully created your dataverse deposit following instructions above, you are given a unique Digital Object Identifier (DOI) for it. You must add this DOI to your paper, together with the below <i>data availability statement</i>. Please add a separate section at the end of your manuscript, just before the references. You can copy and paste this snippet (replacing the part <code>[INSERT YOUR DOI HERE]</code>):
    <br>
    <blockquote style="font-style:italic;">
    <h2>Data and Code Availability</h2>
    Data and Code for this research are available at https://doi.org/[INSERT YOUR DOI HERE].
    $data_short
    </blockquote>

    <br>

    After these steps are completed, your files will be sent back to your editor for final acceptance.
    All this should happen before too long.
    In the meantime, if you have any queries regarding the publication process, please contact jpe@press.uchicago.edu.

    <br>
    <br>
    Thank you again for your cooperation, and congratulations on an excellent replication package.
    <br>
    <br>
    Best wishes,<br>
    Florian
    """

    string(m1,signature())

end


function gmail_rnr(first,paperID,title,url,email1,attachment;email2 = nothing)
    if !isfile(attachment)
        error("the file $attachment does not exist")
    end

    to = isnothing(email2) ? [author_email(email1)] : [author_email(email1), author_email(email2)]
    body = gmail_rnr_body(first,paperID,title,url)
    gmail_draft(
        to,
        "JPE Reproducibility Checks Outcome",
        body,
        [attachment]
    )
end

function gmail_rnr_body(first,paperID,title,url)
    m1 = """
    Dear $first,
    <br>
    <br>
    Thank you for providing us with the replication
    package for your paper titled \"$title\", with manuscript ID $paperID.
    Please find attached the report with the outcome of our checks.
    As you will see in the report, the reproducibility team has identified
    a few issues that need to be fixed.

    <h3>Outline of Issues 📝</h3>


    <i>All required changes in your README are indicated by {REQUIRED}.</i>
    <br>

    <ol>
    <li>Item 1</li>
    <li>Item 2.</li>
    </ol>

    Could you please address these issues and resubmit the package like before? Please use this link:<br><br>

    $url

    <br>
    <br>

    We need you to submit the entire package again because updating
    the replication package ourselves increases the potential risk
    that the files you intend to submit for possible publication may be mishandled.

    <br>
    <br>

    Please also submit a letter addressed to me explaining how you
    dealt with each of the issues raised in the report.
    Once your package has arrived, I will return it to the reproducibility team 
    for another check.
    <br>
    <br>
    <h3>Deadline ⏰</h3>
    It is our policy to ask for the submission of your replication package within 30 days, i.e., by $(Dates.format(today() + Day(30), dateformat"d U Y")). Please let me know if you foresee any problems with meeting this deadline.
    <br>
    <br>

    I would like to thank you for your cooperation and I
    look forward to receiving your revised package.
    <br>
    <br>

    Best wishes,<br>
    Florian
    """

    string(m1,signature())
end


function gmail_file_request(name,paperID,title,url,email1;email2 = nothing, JO = false, paper_url = nothing)
    if JO
        body = gmail_file_request_JO_body(name,paperID,title,url)
    gmail_send(
        email1,
        "Request for Paper (PDF) upload from DE for $paperID",
        body,
        []
    )

    else
        to = isnothing(email2) ? [author_email(email1)] : [author_email(email1), author_email(email2)]
        body = gmail_file_request_body(name,paperID,title,url,paper_url)
        gmail_send(
            to,
            "JPE Replication Package $paperID Upload Request",
            body,
            []
        )
    end
end

function gmail_file_request_JO_body(authorlast,paperID,title,url)
    @debug authorlast paperID title url
    m1 = """
    <h1>Data Editor's Upload Request</h1>

    <table border="1" cellpadding="4" cellspacing="0" width="100%">
    <tr>
        <td width="10%">paper ID</td>
        <td>$(paperID)</td>
    </tr>
    <tr>
        <td width="10%">Title</td>
        <td>$(title)</td>
    </tr>
    <tr>
        <td width="10%">Author</td>
        <td>$(authorlast)</td>
    </tr>
    <tr>
        <td width="10%">Upload link</td>
        <td>$(url)</td>
    </tr>
    </table>
    <br>
    <br>
    Dear Journal Office,
    <br>
    <br>
    Please upload the conditionally accepted version of the paper and online appendix in PDF format of $paperID, by author $(authorlast) and titled \"$title\", using this dropbox file request link:
    <br>
    <br>
    $url
    <br>
    <br>
    Thanks!
    <br>
    <br>

    Best wishes,<br>
    Florian
    """

    string(m1,signature())
end

function gmail_file_request_body(first,paperID,title,url,paper_url = nothing)
    @debug first paperID title url paper_url

    m1 = """
    Dear $first,
    <br>
    <br>
    I am the Data Editor of the JPE.
    I would like to invite you to submit your replication package for your paper titled \"$title\", with manuscript ID $paperID, as a single zip file via this dropbox file request link:
    <br>
    <br>
    $url
    <br>
    <br>

    Please review the required contents of your replication package described at https://jpedataeditor.github.io/ .
    <br>
    <br>
    $(isnothing(paper_url) ? "" : """
    Please use the following dropbox upload link to also share the latest version of your paper (both in pdf and latex format, if applicable). Please let me know if there are any changes between that version and what was conditionally accepted by your handling editor:
    <br>
    $paper_url
    <br>
    <br>
    """)
    It is our policy to ask for the submission of your replication package within 30 days, i.e., by $(Dates.format(today() + Day(30), dateformat"d U Y")). If you foresee a problem with meeting this deadline, you will need to request an extension. 
    <br>
    <br>

    I'm looking forward to receiving your replication package. 
    <br>
    <br>

    Best wishes,<br>
    Florian
    """

    string(m1,signature())
end

function gmail_late_author(first,paperID,title,days,email1;email2 = nothing, draft = true, cc = journal_manager_email())
    to = isnothing(email2) ? [author_email(email1)] : [author_email(email1), author_email(email2)]
    body = gmail_late_author_body(first,paperID,title,days)
    subject = "Reminder: Outstanding Replication Package for $paperID"
    if draft
        gmail_draft(
            to,
            subject,
            body,
            [];
            cc = cc
        )
    else
        gmail_send(
            to,
            subject,
            body,
            [];
            cc = cc
        )
    end
end

function gmail_late_author_body(first,paperID,title,days)
    @debug first paperID title days

    m1 = """
    Dear $first,
    <br>
    <br>
    I am writing to follow up on your replication package for the paper titled \"$title\", with manuscript ID $paperID.
    <br>
    <br>
    I have now been waiting $days days for this package. Let me remind you that until your package does not clear our reproducibility checks, your paper will not be published and remains in conditional acceptance status (i.e. <i>not</i> forthcoming).
    <br>
    <br>
    Please let me know your expected timeline for submitting the package, or let me know if you are facing any difficulties that are delaying it.
    <br>
    <br>
    I'm looking forward to hearing from you soon.
    <br>
    <br>
    With kind regards,<br>
    Florian
    """

    string(m1,signature())
end

function replicator_gift_email_body(first, title, url, password)
    m1 = """
    Dear $first,
    <br>
    <br>
    As a small thank-you for your careful replication work on "$title", I wanted to share the final published version of the paper with you.
    <br>
    <br>
    You can download it here: <a href="$url">$url</a><br>
    Password: $password
    <br>
    <br>
    Thanks again for your excellent work, it makes a real difference to the quality of what we publish.
    <br>
    <br>
    With kind regards,
    <br>
    Florian
    """
    string(m1, signature())
end

function gmail_farewell(first, email)
    subject = "Thank you for your time with the JPE Reproducibility Team"
    body = gmail_farewell_body(first)
    gmail_draft(
        [author_email(email)],
        subject,
        body,
        []
    )
end

function gmail_farewell_body(first)
    m1 = """
    Dear $first,
    <br>
    <br>
    I am writing to let you know that you have been removed from the JPE Reproducibility Team.
    <br>
    <br>
    Practically, this means that this is no longer an ongoing engagement, so please do not list it as such on your CV going forward. I will also be removing your access to our GitHub organization and our Slack workspace.
    <br>
    <br>
    I want to take this opportunity to thank you for your commitment to this work during your time with us. What we deliver as a service depends 100% on your effort, and I am grateful for the time you have dedicated to this.
    <br>
    <br>
    If you ever wish to come back, you would be very welcome; just reach out and we will see where we can fit you back in.
    <br>
    <br>
    With kind regards,<br>
    Florian
    """
    string(m1, signature())
end

function signature()
    """
    <br>
    <br>
    --<br>
    Florian Oswald<br>
    Data Editor<br>
    Journal of Political Economy<br>
    email: jpe.dataeditor@gmail.com<br>
    web (JPE) : https://jpedataeditor.github.io/<br>
    web (personal) : https://floswald.github.io/
    """
end

# low level functions interfacing with the python client
function gmail_send(to,subject,body,attachments; from = "'JPE Data Editor' <jpe.dataeditor@gmail.com>", cc = nothing)
    py"send_email"(to,subject,body,from,attachments,cc)
end

function gmail_draft(to,subject,body,attachments; from = "'JPE Data Editor' <jpe.dataeditor@gmail.com>", cc = nothing)
    py"create_draft"(to,subject,body,from,attachments,cc)
end


function generate_upload_instructions(paperid::String)
    # generate presigned upload URL via mc
    mc_output = readchomp(`mc share upload --recursive onyxia/floswald/uploads/$paperid`)
    
    # extract the curl command
    curl_line = filter(l -> startswith(l, "Share:"), split(mc_output, "\n"))
    curl_cmd = replace(first(curl_line), "Share: " => "")
    curl_cmd = replace(curl_cmd, "curl " => "curl --progress-bar ")

    
    # write shell script - user provides filepath as $1 argument
    script_path = joinpath(tempdir(), "upload_$(paperid).sh")
    open(script_path, "w") do io
        write(io, """#!/bin/bash
FILE=\$1
$(replace(curl_cmd, "<FILE>" => "\$FILE", "<NAME>" => "/\$(basename \$FILE)"))
""")
    end
    chmod(script_path, 0o755)
        
    return script_path
end


function gmail_send_s3(paperID)
    df = db_filter_paper(paperID)
    r = NamedTuple(df[1, :])
    path = generate_upload_instructions(paperID)

    gmail_s3_request(r.firstname_of_author, paperID,r.title,author_email(r.email_of_author),path,email2 = ismissing(r.email_of_second_author) ? nothing : author_email(r.email_of_second_author))

end

function gmail_s3_request(name,paperID,title,email1,attachment;email2 = nothing,isdraft = true)
    
    to = isnothing(email2) ? [author_email(email1)] : [author_email(email1), author_email(email2)]
    body = gmail_s3_request_body(name,paperID,title)
    if isdraft
        gmail_draft(
            to,
            "JPE Replication Package $paperID S3 Upload Request",
            body,
            [attachment]
        )

    else

        gmail_send(
            to,
            "JPE Replication Package $paperID S3 Upload Request",
            body,
            [attachment]
        )
    end
end


function gmail_deletion_reminder(first, email, caseID, slug, paperID)
    subject = "Please delete the $slug package from your system"
    body = gmail_deletion_reminder_body(first, caseID, slug, paperID)
    gmail_send(
        [author_email(email)],
        subject,
        body,
        []
    )
end

function gmail_deletion_reminder_body(first, caseID, slug, paperID)
    doi = db_get_doi(paperID)
    dv_url = "https://dataverse.harvard.edu/dataset.xhtml?persistentId=$doi"
    m1 = """
    Dear $first,
    <br>
    <br>
    I am writing to let you know that I have accepted the package <b>$caseID</b> ($slug) into the dataverse of the Journal of Political Economy. 🎉
    You can find the published package here, check it out: <a href="$dv_url">$dv_url</a>
    <br>
    <br>
    As a result, your work on this package is fully complete. Under the terms of your confidentiality agreement with the University of Chicago Press, you are required to <b>permanently delete all versions of the replication package from your systems immediately</b>. This includes:
    <br>
    <ul>
    <li>The replication package files (data, code, and any other materials)</li>
    <li>Any local copies on your computer, external drives, or remote servers (including Nuvolos and other systems)</li>
    <li>Any cloud storage copies (Dropbox, Google Drive, OneDrive, Onyxia etc.)</li>
    </ul>
    
    Please confirm deletion by replying to this email with a brief acknowledgement. Thank you for your diligence in handling confidential materials.
    <br>
    <br>
    Many thanks again for your excellent work on this replication check!
    <br>
    <br>
    Best wishes,<br>
    Florian
    """
    string(m1, signature())
end


function gmail_s3_request_body(first,paperID,title)
    @debug first paperID title

    m1 = """
    Dear $first,
    <br>
    <br>
    I am sending you a bash script to upload your replication package for your paper titled \"$title\", with manuscript ID $paperID into our S3 secure filestore. The dropbox approach is not suitable for your large package, unfortunately. My solution below requires you to have access to a bash command line. Please let me know if that is an issue and we will look for alternatives.

        <br>
        <br>

    You should upload this using the attached bash script, which contains a <code>curl</code> command - please have a look at the command before you run it. Running it works as follows:

    <br>
    <ol>
    <li> Save the attached file <code>upload_$(paperID).sh</code> to your downloads directory.
    <li> In your command line terminal, navigate to the downloads folder.
    <li> In your downloads folder, make the script executable on the command line with <code>chmod +x upload_$(paperID).sh</code>.
    <li> From there, run it as a bash script: <code>./upload_$(paperID).sh /path/to/your/replication.zip</code>
    <li> If you have multiple files, just repeat: <code>./upload_$(paperID).sh /path/to/your/data.zip</code>
    </ol>

    <i>Notice the script works only for the next 7 days!</i>
    <br>
    <br>
    I'm looking forward to receiving your replication package.
    <br>
    <br>

    Best wishes,<br>
    Florian
    """

    string(m1,signature())
end

"""
    generic_email(paper_id::String)

Create a Gmail draft with a generic templated message about `paper_id`.
Looks up the paper's title and author email(s) in the database and addresses
the primary author by first name only -- the second author's first name is
never captured anywhere in this schema, only their email (see
`email_of_second_author`), so they're included as a recipient but not named
in the greeting. Leaves a placeholder in the body for the actual message,
to be filled in before sending the draft.
"""
function generic_email(paper_id::String)
    r = db_filter_paper(paper_id)
    nrow(r) == 1 || error("Paper ID $paper_id not found or has multiple entries")
    r = r[1, :]

    email2 = ismissing(r.email_of_second_author) ? nothing : r.email_of_second_author
    to = isnothing(email2) ? [author_email(r.email_of_author)] : [author_email(r.email_of_author), author_email(email2)]

    body = generic_email_body(r.firstname_of_author, paper_id, r.title)

    gmail_draft(
        to,
        "Message about your paper $paper_id",
        body,
        []
    )
end

function generic_email_body(first, paper_id, title)
    m1 = """
    Dear $first,
    <br>
    <br>
    I am writing in relation to your paper with ID $paper_id, titled "$title".
    <br>
    <br>
    [INSERT YOUR MESSAGE HERE]
    <br>
    <br>
    With kind regards,
    """

    string(m1, signature())
end