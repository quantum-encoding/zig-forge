pub const version = "zsudo 2.0.0\n";

pub const help =
    \\Usage: zsudo [-u USER] COMMAND [ARGUMENT]...
    \\       zsudo --check FILE
    \\
    \\Run a command as another user, root unless -u names one, if /etc/zsudo.conf allows it.
    \\You are asked for your own password, on the terminal, every time.
    \\
    \\  -u USER       the user to run the command as
    \\  --check FILE  say whether FILE is a usable configuration, and change nothing
    \\  --help        show this text
    \\  --version     show the version
    \\
    \\Nothing is allowed until root has written /etc/zsudo.conf. One rule to a line:
    \\
    \\  allow alice as root run any
    \\  allow :ops as root run /usr/bin/systemctl restart nginx
    \\
    \\A program that is named must be run with exactly the arguments that follow it. There is no way
    \\to allow others: write a line for each. One line with a mistake makes the whole file unusable.
    \\
    \\Limits:
    \\  It does not use PAM. A second factor, or a rule against repeated attempts, that is set up
    \\  there does not apply here, and accounts that are not in /etc/passwd cannot use it.
    \\  "run any", or a program that can start others or write files, gives away the whole account
    \\  it runs as.
    \\  Programs that already run as you can still read what you type, or use up your attempts.
    \\
;
