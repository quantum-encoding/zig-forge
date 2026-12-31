# zigix_monitor

A system monitor in the terminal: what the window of `../zmonitor_ui` shows, for a machine that one
reaches over SSH. Both have their parsers, rates and orders from the same files (`../zmonitor_ui/src/data.zig`),
so that they show the same numbers.

Unaudited.

| Page | |
|---|---|
| 1 Overview | A curve for each CPU, memory, disks, network, temperature, the busiest programs |
| 2 CPUs | The same curves, larger, with clock rate and temperature of each |
| 3 Memory | Used and cache, and the programs that have the most |
| 4 Disks, 5 Network | A curve for each device, read and written, received and sent |
| 6 Programs | All, sorted by a column |
| 7 Services | Whether anybody listens at the ports of well-known services |
| 8 Log | What changed while the monitor ran: load, memory, damaged frames |

In a CPU's curve the time in which it waited for a lock of the kernel is a second area, on systems that
count it (`/proc/vitals`). What a system does not count is not shown, with a word why.

A column of a curve is one second, the newest at the right. The page is looked at once a second, and only
characters that changed are sent. At the lower right it says what it costs itself.

## Keys

`1` to `8`, Left and Right, Tab: another page. On Programs, Left and Right choose the column and Space
turns the order round. Up, Down, Page Up and Down, Home and End scroll. `q`, Esc or Ctrl+C: end.

It ends no programs; the window does.

## Build

```sh
zig build                                  # zig-out/bin/zigix-monitor
zig build -Dtarget=x86_64-linux-none       # needs no C library: runs on Zigix, too
zig build test
zig build screen -- 1 16 150 44            # page 1 of a made-up machine with 16 CPUs, 150 by 44
```

It reads `/proc`, so it has something to show on Linux and Zigix only.
