//! zpgrep - print the ids of processes chosen by name and other traits, as procps pgrep does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\
    \\Usage:
    \\ zpgrep [options] <pattern>
    \\
    \\Options:
    \\ -d, --delimiter <string>  specify output delimiter
    \\ -l, --list-name           list PID and process name
    \\ -a, --list-full           list PID and full command line
    \\ -v, --inverse             negates the matching
    \\ -w, --lightweight         list all TID
    \\ -c, --count               count of matching processes
    \\ -f, --full                match against the full command line
    \\ -g, --pgroup <PGID,...>   match listed process group IDs
    \\ -G, --group <GID,...>     match real group IDs
    \\ -i, --ignore-case         match case insensitively
    \\ -n, --newest              select most recently started
    \\ -o, --oldest              select least recently started
    \\ -O, --older <seconds>     select where older than seconds
    \\ -P, --parent <PPID,...>   match only child processes of the given parent
    \\ -s, --session <SID,...>   match session IDs
    \\     --signal <sig>        signal to send (either number or name)
    \\ -t, --terminal <tty,...>  match by controlling terminal
    \\ -u, --euid <ID,...>       match by effective IDs
    \\ -U, --uid <ID,...>        match by real IDs
    \\ -x, --exact               match exactly with the command name
    \\ -F, --pidfile <file>      read a PID from file
    \\ -L, --logpidfile          fail if PID file is not locked
    \\ -r, --runstates <state>   match runstates [D,S,Z,...]
    \\ -A, --ignore-ancestors    exclude our ancestors from results
    \\ -H, --require-handler     match only if a handler for the signal is present
    \\     --cgroup <grp,...>    match by cgroup v2 names
    \\     --ns <PID>            match processes in the same namespaces as <PID>
    \\     --nslist <ns,...>     namespaces that --ns compares: ipc, mnt, net, pid,
    \\                           user, uts (default all)
    \\
    \\ -h, --help     display this help and exit
    \\ -V, --version  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zpgrep", help, run);
}

fn run(args: []const []const u8) u8 {
    return core.digest.pgrep.main(.pgrep, help, args);
}
