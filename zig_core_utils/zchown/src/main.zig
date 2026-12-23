//! zchown - change file owner and group, as GNU chown does.

const core = @import("core");

pub const std_options = core.std_options;

const help =
    \\Usage: zchown [OPTION]... [OWNER][:[GROUP]] FILE...
    \\  or:  zchown [OPTION]... --reference=RFILE FILE...
    \\Change the owner and/or group of each FILE to OWNER and/or GROUP.
    \\With --reference, change the owner and group of each FILE to those of RFILE.
    \\
    \\  -c, --changes          like verbose but report only when a change is made
    \\  -f, --silent, --quiet  suppress most error messages
    \\  -v, --verbose          output a diagnostic for every file processed
    \\      --dereference      affect the referent of each symbolic link (this is
    \\                         the default), rather than the symbolic link itself
    \\  -h, --no-dereference   affect symbolic links instead of any referenced file
    \\      --from=CURRENT_OWNER:CURRENT_GROUP
    \\                         change the ownership of each file only if its current
    \\                         owner and/or group match those specified here; either
    \\                         may be omitted
    \\      --no-preserve-root  do not treat '/' specially (the default)
    \\      --preserve-root    fail to operate recursively on '/'
    \\      --reference=RFILE  use RFILE's ownership rather than specifying values;
    \\                         RFILE is always dereferenced if a symbolic link
    \\  -R, --recursive        operate on files and directories recursively
    \\
    \\These say how -R goes through a hierarchy; the last one given takes effect:
    \\  -H                     if a command line argument is a symbolic link to a
    \\                         directory, traverse it
    \\  -L                     traverse every symbolic link to a directory encountered
    \\  -P                     do not traverse any symbolic links (default)
    \\
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
    \\Owner is unchanged if missing.  Group is unchanged if missing, but changed to
    \\the login group if implied by a ':' following a symbolic OWNER.  OWNER and GROUP
    \\may be numeric as well as symbolic.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zchown", help, run);
}

fn run(args: []const []const u8) u8 {
    return core.fs.chownMain(args, false);
}
