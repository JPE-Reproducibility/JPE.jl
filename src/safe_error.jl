# Spliced into the generated runner_precheck.jl (see write_runner_script).

"""
    safe_error_summary(e)

One-line description of `e` that is safe to write into a report authors can
read. Printing an exception from a failed subprocess dumps its `Cmd`, including
the whole environment (download links and all), so only `ErrorException`
messages are passed through; anything else is reduced to its type, plus the
exit code for a failed process.
"""
function safe_error_summary(e)
    e isa ProcessFailedException && return "command exited with code $(join((p.exitcode for p in e.procs), ", "))"
    e isa ErrorException && return e.msg
    return "$(typeof(e)) (details in the runner log)"
end
