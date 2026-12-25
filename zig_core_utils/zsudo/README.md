# zsudo

Runs a command as another user, if `/etc/zsudo.conf` allows it, after asking for your own
password. It is small and strict, in the manner of OpenBSD's `doas`. It does not read
`/etc/sudoers` and does not take `sudo`'s options.

**It is under review and not part of any release. Do not install it on a machine that matters.**

    zsudo [-u USER] COMMAND [ARGUMENT]...
    zsudo --check FILE

One static program for Linux 5.9 or later on x86_64 and arm64, without libc. On macOS it refuses to run.

## Configuration

Nobody may do anything until root writes `/etc/zsudo.conf`. One rule to a line:

    # who          as whom   what
    allow alice    as root   run any
    allow :ops     as root   run /usr/bin/systemctl restart nginx
    allow bob      as www    run /usr/bin/id

- `:ops` is a group. Names must be in `/etc/passwd` and `/etc/group`; numbers are not taken.
- A program that is named is run with exactly the arguments that follow it, and with none if none
  follow. There is no way to allow others: write a line for each command.
- One line may be `shared-terminal warn`; see Passwords.
- Rules only allow, so their order means nothing. There are no exceptions, aliases, patterns,
  quotes, variables or included files, and an argument with a space cannot be written.
- A line that is not exactly of this form, a missing last line break, a line over 1024 bytes or a
  file over 64 KiB makes the whole file unusable: then nobody may run anything.
- The file, `/etc` and `/` must belong to root and be writable by nobody else.

`zsudo --check FILE` tries a file out, without privilege, and points at unknown names and at programs
that are known to give the account away. Run by root, it also says when the logs have grown large.

**Many programs give the whole account away.** Shells, editors, interpreters, pagers and package
managers can start other programs or write files, some only at a key press. `--check` points at the
best-known ones. Its list is not complete, so think about each program you name.

**A named program** must be one that only root can change: the file, every folder and every link on
the way. For a script that goes for its interpreter too, which must be a binary named by its full
path. `#!/usr/bin/env` is refused, because it looks for another program. A command without a slash
is looked for in `/usr/local/sbin`, `/usr/local/bin`, `/usr/sbin`, `/usr/bin`, `/sbin` and `/bin`,
never in your own `PATH`. Under `run any` a path is run as it is given.

## What the command gets

- A new environment: `PATH` as above, `HOME`, `SHELL`, `USER` and `LOGNAME` of the target user,
  `ZSUDO_USER` and `ZSUDO_UID` for the caller, and `TERM`, `COLORTERM`, `LANG` and `LC_*` if they
  are plain words.
- Umask 022, no ignored or blocked signals, no open files but 0 to 2, the limits of the system's
  first process, no core dumps. The working folder stays yours.
- Ordinary priority for processor and disk, all processors, no wish to be killed first when memory is
  short, and a new, empty session keyring.
- A terminal of its own, so that it cannot type into yours. Ctrl-C, Ctrl-Z, `fg`, `bg` and changes
  of the window's size work as usual. In a pipeline it takes your typing only once it reads.
- If your terminal goes away, it gets a hang-up signal. If it goes on for more than five seconds,
  that is logged. What it leaves in the background gets the same signal when it
  ends: use `setsid` or a service for what must stay.

**Not reset**, because it belongs to your session and not to a process: the control group, with its
limits on memory, processor time and number of processes, and with its freeze and kill switches; also
the audit login id and the namespaces. A ban on memory that is both writable and executable
(`PR_SET_MDWE`) and settings against processor flaws cannot be taken back by anybody. A command that must not depend on them should be a service.

It ends with the command's status, or by the same signal. It ends with 1 if it refused, 126 if the
command could not be run and 127 if it was not found.

## Passwords

They are read from the terminal, never from standard input, and asked for every time.

**After `su` to somebody else, or after somebody else has used your terminal, do not type a password there
again. Open a new terminal.** That is the only sure way, with zsudo as with any other program. What zsudo
does about it by itself:

- **It does not accept a password that another program may have read, and tells you to change it.** The
  kernel lets one program at a time wait for a line from a terminal. zsudo sends away whoever waits
  already, begins one single read, and prints the prompt once the kernel shows that this read has the
  terminal. While it does, others get nothing, seen or not. A program can break zsudo's read off, for
  instance by changing the terminal's settings. It can then get all that you typed, also what you typed
  before that. zsudo cannot prevent this. It notices it, since only Enter, Ctrl-C and Ctrl-D end its prompt,
  always these three, and any other end or any change of the settings is taken for such an attack. It
  then throws away what you go on typing, until Enter or a second without a key, as far as it still can.
- **The warning can be painted over**, by whoever has the terminal. So it is also in the log, and zsudo repeats
  it at your next prompts, on whatever terminal, until you have given the right password in another terminal
  session than the one where it happened, or the system has been restarted. If it happened in more than four
  sessions, only a restart ends it. It never keeps you from using zsudo.
- **If a password that you are sure of is refused, or zsudo ends in a way that you do not expect, open a new
  terminal** and use it there. Another program on the terminal can throw away keys that you press, so that the
  password is wrong. That counts as your attempt, and after five of them you have to wait, on every terminal.
- **It looks for programs of other users on your terminal, and does not ask if it finds one.** It names the
  user. This finds what was left behind carelessly, not what hides: `/proc` does not show a terminal that
  is kept in a socket or an io_uring, or by a program outside a container. Programs of root's do not count,
  nor those that can only write to the terminal. zsudo looks again while you type. The time for a look is
  limited, so that nobody can hold zsudo up with many open files; if it was not enough, zsudo says so and
  asks. An administrator can put the line `shared-terminal warn` into `/etc/zsudo.conf`: then zsudo warns
  and asks even if it finds one. The caller cannot change this. `hidepid` on `/proc` makes no difference.
- **A command gets a terminal of its own**, so what it leaves behind, also as another user with `-u`, does
  not have yours.

It also refuses if a program is already waiting for input there, such as `fzf` in `zsudo ls | fzf`.

**What it cannot do.** A program that has your terminal can print something that looks like zsudo's prompt,
and read what you type then. Your own programs can do that and more: they have to be trusted. If the
control group that zsudo runs in is frozen and goes on, which you can do and another user cannot, the
kernel begins the read anew and another program may be faster. If the whole system sleeps, zsudo gives
up instead. zsudo needs `/proc/PID/wchan` for all this: on a kernel without it no password is asked for.

Hashes in `/etc/shadow` may be yescrypt (`$y$`), SHA-512 (`$6$`) or SHA-256 (`$5$`) crypt. Any other is
refused, as are accounts that are locked, expired or without a password, and passwords that have
expired or must be changed.

An attempt is counted before the password is looked at, for each calling account by itself, so many
at once gain nothing. After a wrong one the next must wait three seconds, from the fifth 30 seconds,
doubling up to 15 minutes. The time is taken from a clock that nobody can set. The counts are in
`/run/zsudo`.

After the password, the rule, the accounts, the program and the password's hash are looked at again,
and once more immediately before the start. If any of them is not what it was, nothing is run, nor if
that last look was more than a second ago. What remains is the moment between the last look at the
clock and the start itself, two system calls: a program stopped exactly there runs when it goes on.

## Log

Every command is logged before it is run, in `/var/lib/zsudo/log`, which only root can read. If the
entry cannot be written there, nothing is run. The system's log is offered a copy, once and without
waiting. If it does not take it, the entry is followed by one that says so. It may also take a copy
and then drop it. The folder is not `/var/log`, because on some systems others than root can write there.

When a command that had a terminal ends, that is logged too, with its status. If there is no such entry, it
is still running, or its zsudo was killed: whoever started a command can do that.

Refusals are logged too, the first ten of an account in an hour one by one. After that there is an
entry at 100, 1000 and so on. The next entry of that account that is logged in full says how many
attempts and refusals were left out, also those whose `zsudo` was killed before it could log them.
A password prompt that somebody broke off does not fall under this: it always has an entry of its own, as
long as the account's 1 MB for the hour lasts.

A folder name over 512 bytes is cut to its end. Special characters are written as `\xNN`. A command whose entry would be longer than 64 KB is refused:
use fewer files, or put it in a script. The commands of one account may add 1 MB in an hour; after that
they are refused until the hour is over. Root's own are not limited. A script needs a rule of its own if yours name the program.

1 MB of disk space is set aside for commands that run, where the file system can do that. At 8 MB the
file is put away as `log.DATE.NUMBER` and a new one takes its place in one step. zsudo never deletes
one: `package/zsudo.tmpfiles.conf` is a rule for systemd that does it after a year. The disk is not waited for, so a power failure can lose the last entries.

**Believe this file, not the system's log**, where anybody can write entries that look like zsudo's.
Whoever may run anything as root can change this file too.
If your logs are sent to another machine, someone allowed to use zsudo can flood the system's logger so
that an entry does not arrive there; it is still in `/var/lib/zsudo/log`.

## Limits

- **It does not use PAM.** A second factor, or a rule against repeated attempts, that is set up
  there does not apply here. Accounts that are not in `/etc/passwd` cannot use it.
- **`run any` gives away the target account.** So does a rule for a program that can start others or
  write files: editors, pagers, interpreters, package managers.
- **Programs that already run as you** can read what you type, also your password, and can use up your attempts so that
  you have to wait.
- **A command can show a false prompt.** One that runs as another user writes to your terminal like any
  other. Do not type your password if you did not just start `zsudo`.
- **You can stop or kill what runs for you**, also as root, through the control group of your session.
- **It shares the machine.** Somebody who uses up all terminals, processes or disk space can keep others
  from using it.
- **There is no rule without a password**, so scripts and unattended programs cannot use it.
- **Zigix** has no set-user-ID programs, so zsudo refuses to run there.

## Tests

`zig build test` runs the parts that need no privilege. `test/behaviour.py` and `test/faults.py`
install it set-user-ID and need root on a virtual machine that can be thrown away.
