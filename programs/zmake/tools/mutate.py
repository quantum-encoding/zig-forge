#!/usr/bin/env python3
"""Break one rule at a time, run the tests, and say which of them noticed.

    python3 -I tools/mutate.py ZIG [--workers N] [id...]

Works on copies in a temporary directory; this tree is only read. Each mutation replaces a
snippet that must occur exactly once. Its copy then runs the unit tests, the recorded scripts
and the fuzzer (300 makefiles a seed). One that does not compile is a mistake here, not a
catch. Prints a Markdown table; exit 1 if any survived or was invalid.
"""
import argparse, concurrent.futures, os, queue, re, resource, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# id, what is wrong, file, snippet, replacement
M = [
    ('stack-guard', 'no bound on recursion', 'mem', 'if (used > g.budget) return', 'if (used > g.budget and g.budget == 0) return'),
    ('memory-bound', 'no bound on memory', 'mem', 'return more <= l.limit - l.held;', 'return more <= l.limit - l.held or true;'),
    ('recursive-variable', 'a variable may refer to itself', 'expand', 'if (v.expanding and !v.may_recurse) {', 'if (v.expanding and !v.may_recurse and v.name.len == 0) {'),
    ('graves', 'a value is freed while it is expanded', 'make', 'if (m.depth == 0) value.deinit(m.gpa) else', 'if (m.depth < 100) value.deinit(m.gpa) else'),
    ('newer', 'a prerequisite of the same age makes the target old', 'update', 't == Time.missing or t > this_time;', 't == Time.missing or t >= this_time;'),
    ('double-colon-alone', 'a double-colon rule without prerequisites can be up to date', 'update', 'if (f.isDouble() and alone) {', 'if (f.isDouble() and alone and absent) {'),
    ('order-only', 'an order-only prerequisite makes the target old', 'update', '        if (!d.order_only) must = maybe;\n        const z', '        must = maybe;\n        const z'),
    ('always-make', '-B does nothing', 'update', '} else if (m.opt.always_make and f.cmds != null) {', '} else if (m.opt.always_make and f.cmds == null) {'),
    ('circular', 'a circular prerequisite is not said', 'update', '            m.warn(.{}, "Circular {s} <- {s} dependency dropped.", .{ f.name, y.name });\n', ''),
    ('intermediate-kept', 'intermediate files stay', 'update', 'if (f.precious or f.secondary or f.cmd_target) continue;', 'if (f.precious or f.secondary or f.cmd_target or f.intermediate) continue;'),
    ('intermediate-source', 'a file that was there before is removed as intermediate', 'update', '        if (f.mtime_before != Time.missing) continue;\n', ''),
    ('precious', '.PRECIOUS does not keep an intermediate file', 'update', 'if (f.precious or f.secondary or', 'if (f.secondary or'),
    ('optional-include', 'an optional makefile that fails stops the others', 'update', '(m.remaking_makefiles and g.optional);', '(m.remaking_makefiles and g.optional and m.opt.question);'),
    ('optional-message', 'a missing optional makefile is reported', 'update', '    if (g.optional) return;\n', ''),
    ('pattern-stem', 'the rule with the longest stem wins', 'implicit', 'return a.stem.len + a.dir.len < b.stem.len + b.dir.len;', 'return a.stem.len + a.dir.len > b.stem.len + b.dir.len;'),
    ('pattern-replace', 'an equal pattern rule stays beside the new one', 'rules', '            _ = m.rules.orderedRemove(i);\n', '            _ = i;\n'),
    ('override-warning', 'no word on two recipes', 'rules', '} else if (cmds != null and f.cmds != null and f.is_target) {', '} else if (cmds != null and f.cmds != null and !f.is_target) {'),
    ('patsubst-blanks', 'patsubst without % joins blanks', 'text', '    if (!p.wild) return replaceWords(gpa, out, s, p.prefix, to);\n', ''),
    ('patsubst-part', 'patsubst without % replaces parts of words', 'text', 'if (whole) to else from', 'if (whole or true) to else from'),
    ('command-line-wins', 'a makefile overrides the command line', 'vars', 'if (@intFromEnum(origin) < @intFromEnum(own)) {\n                // Not used', 'if (@intFromEnum(origin) > @intFromEnum(own)) {\n                // Not used'),
    ('ignore-prefix', '- before a line does nothing', 'job', 'child.ignore = l.ignore;', 'child.ignore = l.ignore and l.silent;'),
    ('dry-run', '-n runs recipes', 'job', '        if (m.opt.just_print and !l.recursive) {\n            f.pretended = true;\n            continue;\n        }\n        // `:`', '        // `:`'),
    ('dry-run-recursive', '-n does not run + lines', 'job', '        if (m.opt.just_print and !l.recursive) {\n            f.pretended = true;\n            continue;\n        }\n        // `:`', '        if (m.opt.just_print) {\n            f.pretended = true;\n            continue;\n        }\n        // `:`'),
    ('question', '-q runs recipes', 'job', 'if (m.opt.question and !l.recursive) {', 'if (m.opt.question and !l.recursive and l.silent) {'),
    ('env-lazy', 'the environment is made for a recipe that runs nothing', 'job', '        m.commands_started += 1;\n        if (m.opt.just_print', '        if (child.env == null) child.env = try vars.environment(m, scope, c.any_recursive);\n        m.commands_started += 1;\n        if (m.opt.just_print'),
    ('delete-on-error', '.DELETE_ON_ERROR deletes nothing', 'job', '    if (st.kind != .file or st.mtime == f.mtime_before) return;', '    if (st.kind == .file or st.mtime == f.mtime_before) return;'),
    ('listing-spawn', 'a directory is not read again after a command', 'job', '        m.listings.forget();\n        child.pid', '        child.pid'),
    ('listing-shell', 'a directory is not read again after $(shell)', 'shell', '    m.listings.forget();\n', ''),
    ('listing-case', 'the names of a directory are not found in it', 'dirs', 'return std.ascii.eqlIgnoreCase(a, b);', 'return a.len == b.len and a.len == 0;'),
    ('touch-peers', '-t touches one target of a pattern for all', 'job', ' and !(touched and f.peers_by_pattern)) {', ') {'),
    ('makefile-trace', '--trace tells of makefiles', 'make', 'if (m.remaking_makefiles and !m.opt.debug.makefile) return false;', 'if (m.remaking_makefiles and !m.opt.debug.makefile and m.restarts > 9) return false;'),
]
ANSI = re.compile(r'\x1b\[[0-9;]*m')


def limits():
    resource.setrlimit(resource.RLIMIT_CPU, (240, 240))
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def noticed(text):
    who = ['script ' + x for x in re.findall(r'^\s*FAILED (.*?): status', text, re.M)]
    who += ['test ' + x for x in re.findall(r"error: '(?:\w+\.)*test\.([^']*)'", text)]
    who += ['test ' + x for x in re.findall(r"error: '[\w.]*?((?:decl)?test[\w. ,]*)' (?:failed|terminated)", text) if 'test ' + x.removeprefix('test.') not in who]
    return list(dict.fromkeys(who))


def one(zig, mutation, free):
    name, what, file, old, new = mutation
    slot = free.get()
    try:
        with tempfile.TemporaryDirectory() as top:
            tree = top + '/zmake'
            shutil.copytree(HERE, tree, ignore=shutil.ignore_patterns('.zig-cache', 'zig-out'))
            path = '%s/src/%s.zig' % (tree, file)
            with open(path) as f:
                text = f.read()
            if name != 'none':
                if text.count(old) != 1:
                    return mutation, 'INVALID: the snippet occurs %d times' % text.count(old)
                with open(path, 'w') as f:
                    f.write(text.replace(old, new))
            env = dict(os.environ, TMPDIR=top, NO_COLOR='1')
            cache = ['--cache-dir', slot]
            r = subprocess.run([zig, 'build'] + cache, cwd=tree, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if r.returncode != 0:
                return mutation, 'INVALID: ' + r.stdout.decode()[:300].replace('\n', ' ')
            try:
                r = subprocess.run([zig, 'build', 'test', '-Dfuzz=300'] + cache, cwd=tree, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   timeout=300, preexec_fn=limits)
            except subprocess.TimeoutExpired:
                return mutation, 'the time limit'
            if r.returncode == 0:
                return mutation, 'SURVIVED'
            who = noticed(ANSI.sub('', r.stdout.decode('utf-8', 'replace')))
            if not who:
                return mutation, 'UNKNOWN: ' + r.stdout.decode('utf-8', 'replace')[-300:].replace('\n', ' ')
            return mutation, ', '.join(who[:3]) + (' and %d more' % (len(who) - 3) if len(who) > 3 else '')
    finally:
        free.put(slot)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('zig')
    p.add_argument('--workers', type=int, default=4)
    p.add_argument('id', nargs='*')
    o = p.parse_intermixed_args()
    todo = [('none', 'nothing: must survive', 'mem', '', '')] + M
    if o.id:
        todo = [m for m in todo if m[0] in o.id]
    bad = 0
    with tempfile.TemporaryDirectory() as caches, concurrent.futures.ThreadPoolExecutor(o.workers) as ex:
        free = queue.Queue()
        for i in range(o.workers):
            free.put('%s/%d' % (caches, i))
        print('| mutation | file | what is wrong | noticed by |\n|---|---|---|---|')
        for m, who in ex.map(lambda m: one(o.zig, m, free), todo):
            good = (who == 'SURVIVED') == (m[0] == 'none') and not who.startswith(('INVALID', 'UNKNOWN'))
            bad += not good
            print('| `%s` | %s.zig | %s | %s |' % (m[0], m[2], m[1], who), flush=True)
    print('%d of %d as they should be' % (len(todo) - bad, len(todo)))
    sys.exit(bad > 0)


main()
